// The rules the code enforces on the result card, not only the prompt (ERRANDS.md):
//   - every link comes from the run: a url is kept only if a search result or a fetched page in this
//     run had exactly that url (after trimming);
//   - no price without its page: an item without a kept url loses its price, and its detail says so;
//   - lengths and counts are clamped to the contract, and checkedAt is the server's clock.
import { shorten } from "../news/writer.js";
import { hasLink } from "./links.js";
import {
  ErrandResultSchema, isIsoTime, LIMITS, ProposalSchema, TASK_LIMITS, type CardOutput, type ErrandResult, type Proposal, type TaskCardOutput,
} from "./schema.js";

/** "Price not confirmed" in the errand's language (Polish for pl, English otherwise). */
export function unconfirmedPriceNote(language: string): string {
  return language === "pl" ? "Cena niepotwierdzona: brak strony źródłowej." : "Price not confirmed: no source page.";
}

function clean(value: string | null | undefined, max: number): string | undefined {
  if (typeof value !== "string") return undefined;
  const t = value.trim();
  return t ? shorten(t, max) : undefined;
}

/** The site name shown next to a link: the url's host without "www.". */
export function siteOf(url: string): string | undefined {
  try {
    const host = new URL(url).hostname.replace(/^www\./, "");
    return host ? shorten(host, LIMITS.site) : undefined;
  } catch {
    return undefined;
  }
}

export interface CardStats { droppedUrls: number; strippedPrices: number; droppedProposals?: number }

/**
 * What Doddy says aloud: the writer's `spoken` (or, without one, the start of the answer) with markdown and addresses
 * taken out, cut to three sentences and 500 characters. Nothing is returned if a link would still be left in it.
 */
export function spokenOf(...candidates: Array<string | null | undefined>): string | undefined {
  for (const raw of candidates) {
    if (typeof raw !== "string") continue;
    const plain = raw
      .replace(/\bhttps?:\/\/\S+/gi, " ").replace(/\bwww\.\S+/gi, " ")
      .replace(/[*_#`>~|\[\]()]/g, " ").replace(/\s+/g, " ").trim();
    // The whole text is checked before it is cut into sentences: a cut at the dot of "allegro.pl/oferta" would hide the link.
    if (!plain || hasLink(plain)) continue;
    const out = shorten(plain.split(/(?<=[.!?…])\s+/).slice(0, TASK_LIMITS.spokenSentences).join(" "), TASK_LIMITS.spoken);
    if (out) return out;
  }
  return undefined;
}

type RawProposal = TaskCardOutput["proposals"][number];

/**
 * The proposals the code lets through: each is checked against its kind's strict shape, a link may come only from this
 * run (open_link), no text field holds a link, a time must be a real ISO time, and at most three are kept. A proposal
 * that fails any of this is dropped, never repaired, so the app only ever shows one that is complete.
 */
export function buildProposals(raw: readonly RawProposal[], keepUrl: (u: string | null | undefined) => string | undefined): { proposals: Proposal[]; dropped: number } {
  const proposals: Proposal[] = [];
  let dropped = 0;
  const t = (v: string | null | undefined, max: number) => clean(v, max);
  for (const p of raw) {
    const say = t(p.say, TASK_LIMITS.say);
    let draft: Record<string, unknown> | undefined;
    switch (p.kind) {
      case "message":
        draft = { kind: p.kind, say, to: t(p.to, TASK_LIMITS.name), channel: p.channel ?? "text", text: t(p.text, TASK_LIMITS.messageText) };
        break;
      case "calendar_event": {
        const start = p.start?.trim();
        const end = p.end?.trim();
        draft = {
          kind: p.kind, say, title: t(p.title, TASK_LIMITS.name), start,
          // An end that isn't a real time, or isn't after the start, is left out rather than guessed.
          end: end && start && isIsoTime(end) && isIsoTime(start) && Date.parse(end.length === 16 ? `${end}:00Z` : end) > Date.parse(start.length === 16 ? `${start}:00Z` : start) ? end : undefined,
          place: t(p.place, TASK_LIMITS.place),
        };
        break;
      }
      case "reminder":
        draft = { kind: p.kind, say, title: t(p.title, TASK_LIMITS.name), due: p.start?.trim() };
        break;
      case "booking":
        draft = {
          kind: p.kind, say, what: t(p.what, TASK_LIMITS.what), where: t(p.where, TASK_LIMITS.place), when: t(p.when, TASK_LIMITS.when),
          people: typeof p.people === "number" && Number.isInteger(p.people) && p.people >= 1 && p.people <= 50 ? p.people : undefined,
          note: t(p.note, TASK_LIMITS.note2),
        };
        break;
      case "open_link": {
        const url = keepUrl(p.url);
        draft = { kind: p.kind, say, url, site: url ? siteOf(url) : undefined };
        break;
      }
    }
    const parsed = draft ? ProposalSchema.safeParse(JSON.parse(JSON.stringify(draft))) : undefined;
    // No text of a proposal may carry a link, whatever its kind: the url of an open_link is the only address, and it is checked above.
    const texts = parsed?.success ? Object.entries(parsed.data).filter(([k, v]) => typeof v === "string" && k !== "url" && k !== "kind").map(([, v]) => v as string) : [];
    if (!parsed?.success || texts.some(hasLink) || proposals.length >= TASK_LIMITS.proposals) { dropped++; continue; }
    proposals.push(parsed.data);
  }
  return { proposals, dropped };
}

/**
 * Builds the stored card from what the writer returned. `seen` holds every url the run's search
 * results and fetched pages had (trimmed). Returns undefined when nothing usable is left.
 */
export function buildResult(card: CardOutput | TaskCardOutput, seen: ReadonlySet<string>, language: string, now: Date):
  { result: ErrandResult; stats: CardStats } | undefined {
  const stats: CardStats = { droppedUrls: 0, strippedPrices: 0 };
  const keepUrl = (u: string | null | undefined): string | undefined => {
    if (typeof u !== "string" || !u.trim()) return undefined;
    const t = u.trim();
    if (seen.has(t) && t.length <= LIMITS.url && /^https?:\/\/\S+$/.test(t)) return t;
    stats.droppedUrls++;
    return undefined;
  };
  const note = unconfirmedPriceNote(language);

  const sections = card.sections.flatMap((s) => {
    const heading = clean(s.heading, LIMITS.heading);
    const items = s.items.flatMap((i) => {
      const title = clean(i.title, LIMITS.itemTitle);
      if (!title) return [];
      const url = keepUrl(i.url);
      let price = clean(i.price, LIMITS.price);
      let detail = clean(i.detail, LIMITS.detail);
      if (price && !url) {
        price = undefined;
        stats.strippedPrices++;
        // The note always fits: the model's detail is shortened first.
        detail = detail ? `${shorten(detail, LIMITS.detail - note.length - 3)} · ${note}` : note;
      }
      return [{
        title, detail, when: clean(i.when, LIMITS.when), price, url,
        site: url ? siteOf(url) : clean(i.site, LIMITS.site),
      }];
    }).slice(0, LIMITS.items);
    return heading && items.length ? [{ heading, kind: s.kind, items }] : [];
  }).slice(0, LIMITS.sections);

  const sources: ErrandResult["sources"] = [];
  const used = new Set<string>();
  for (const s of card.sources) {
    const url = keepUrl(s.url);
    if (!url || used.has(url)) continue;
    used.add(url);
    sources.push({ title: clean(s.title, LIMITS.sourceTitle) ?? siteOf(url) ?? url.slice(0, LIMITS.sourceTitle), url, site: siteOf(url) });
    if (sources.length === LIMITS.sources) break;
  }

  const answer = clean(card.answer, LIMITS.answer);
  if (!answer) return undefined;
  const asked = card.budget ? clean(card.budget.asked, LIMITS.budgetAsked) : undefined;
  // A task's card also carries what is said aloud and the proposed next steps (the errand card has neither).
  let spoken: string | undefined;
  let proposals: Proposal[] | undefined;
  if ("spoken" in card) {
    spoken = spokenOf(card.spoken, answer);
    const built = buildProposals(card.proposals ?? [], keepUrl);
    stats.droppedProposals = built.dropped;
    if (built.proposals.length) proposals = built.proposals;
  }
  const draft = {
    answer,
    ...(spoken ? { spoken } : {}),
    ...(proposals ? { proposals } : {}),
    sections,
    recommendation: clean(card.recommendation, LIMITS.recommendation),
    budget: card.budget && asked ? { asked, within: card.budget.within } : undefined,
    next: card.next.flatMap((n) => clean(n, LIMITS.nextLine) ?? []).slice(0, LIMITS.next),
    sources,
    checkedAt: now.toISOString(),
  };
  // Drop undefined keys so the stored JSON has no nulls, then check the contract once more.
  const parsed = ErrandResultSchema.safeParse(JSON.parse(JSON.stringify(draft)));
  return parsed.success ? { result: parsed.data, stats } : undefined;
}
