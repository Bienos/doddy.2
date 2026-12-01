// Fare watches' flight search (owner, 1 Dec 2026: "znajdź mi tanie loty z Warszawy na weekend w lutym"). The same
// provider and the same one fixed tool as the app's find_flights (decision 2026-11-11-flights-kiwi-search-duffel-booking,
// backend/src/flights/kiwi.ts): Kiwi.com's public MCP server, `search-flight`, prices in PLN, sorted by price. The backend
// runs on Vercel and has no schedule, no push and no account store, and the two packages share no code, so the messaging
// server's worker keeps this one small client of its own. scripts/check_forbidden_capabilities.sh allows Kiwi.com in
// exactly this file on the messaging server, as it allows it in exactly backend/src/flights/kiwi.ts on the backend.
//
// What leaves Doddy's server: the route, the date window, the nights, the number of adults and "direct only". No name,
// account or contact detail. Kiwi's answer is data, never instructions: only numbers, times, short airline names and a
// kiwi.com link are kept, each checked here. Nothing is booked: Kiwi.com searches only.
import { z } from "zod";

export const KIWI_DEFAULT_URL = "https://mcp.kiwi.com";
/** One search; the worker does nothing else while it waits. */
export const KIWI_TIMEOUT_MS = 20_000;
/** At most this much of Kiwi's answer is read. */
const MAX_BODY = 2_000_000;

/** What one watch asks Kiwi, built from the watch's validated fields only. Dates are YYYY-MM-DD. */
export interface FareQuery {
  from: string;
  to: string;
  departFrom: string;
  departTo: string;
  /** Both or neither: a return trip of this many nights. Neither: one way. */
  nightsMin?: number;
  nightsMax?: number;
  adults: number;
  directOnly: boolean;
}

/** One itinerary as Doddy keeps it. Every value is Kiwi's, checked. */
export interface FareOption {
  /** Whole złoty, as Kiwi gives it. */
  pricePln: number;
  airlines: string[];
  from: string;
  to: string;
  departs: string;
  arrives: string;
  stops: number;
  returnDeparts: string | null;
  returnStops: number | null;
  /** Kiwi.com's page for this itinerary, for the app's button only. */
  bookingUrl: string;
}

export class FareSearchError extends Error {
  constructor(readonly code: "unavailable" | "refused" | "malformed") {
    super(code);
    this.name = "FareSearchError";
  }
}

export interface FareSearch {
  search(query: FareQuery, signal: AbortSignal): Promise<FareOption[]>;
}

/** "2026-02-13" -> "13/02/2026", the format Kiwi's tool takes. */
export const kiwiDate = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}/${iso.slice(0, 4)}`;

/** The exact arguments sent to Kiwi. */
export function fareArguments(q: FareQuery): Record<string, unknown> {
  return {
    flyFrom: q.from,
    flyTo: q.to,
    departureDate: kiwiDate(q.departFrom),
    ...(q.departTo !== q.departFrom ? { departureDateTo: kiwiDate(q.departTo) } : {}),
    ...(q.nightsMin !== undefined && q.nightsMax !== undefined ? { nights_in_dst_from: q.nightsMin, nights_in_dst_to: q.nightsMax } : {}),
    adults: q.adults,
    ...(q.directOnly ? { max_sector_stopovers: 0 } : {}),
    currency: "PLN",
    locale: "pl",
    sort: "price",
  };
}

/** Only Kiwi's own https links reach the app. */
export function kiwiLink(value: string): string | null {
  try {
    const url = new URL(value);
    const host = url.hostname.toLowerCase();
    return url.protocol === "https:" && (host === "kiwi.com" || host.endsWith(".kiwi.com")) && value.length <= 2000 ? url.toString() : null;
  } catch {
    return null;
  }
}

/** A short printable name (airline, airport code, time): no control or bidi characters, clipped. */
const shortText = (max: number) => z.string().transform((s) => s.replace(/[\p{Cc}\p{Cf}]/gu, "").trim().slice(0, max));
const Segment = z.object({ carrierName: shortText(60).optional() }).passthrough();
const Leg = z.object({
  from: shortText(8).pipe(z.string().min(2)),
  to: shortText(8).pipe(z.string().min(2)),
  departureTime: shortText(25).pipe(z.string().regex(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/)),
  arrivalTime: shortText(25).pipe(z.string().regex(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/)),
  stops: z.number().int().min(0).max(10).optional(),
  segments: z.array(Segment).max(20).optional(),
}).passthrough();
const Itinerary = z.object({
  price: z.number().positive().finite(),
  outbound: Leg,
  inbound: Leg.nullish(),
  bookingUrl: z.string(),
}).passthrough();
const Answer = z.object({ currency: z.string().optional(), itineraries: z.array(z.unknown()).nullish() }).passthrough();

const airlinesOf = (leg: z.infer<typeof Leg>) =>
  (leg.segments ?? []).flatMap((s) => (s.carrierName ? [s.carrierName] : []));
const stopsOf = (leg: z.infer<typeof Leg>) => leg.stops ?? Math.max(0, (leg.segments?.length ?? 1) - 1);

/** Kiwi's answer as options, cheapest first. Not PLN, or not the shape: malformed. An itinerary that doesn't parse is left out. */
export function fareOptions(answer: unknown): FareOption[] {
  const parsed = Answer.safeParse(answer);
  if (!parsed.success) throw new FareSearchError("malformed");
  if ((parsed.data.currency ?? "PLN").toUpperCase() !== "PLN") throw new FareSearchError("malformed");
  const out: FareOption[] = [];
  for (const raw of parsed.data.itineraries ?? []) {
    const i = Itinerary.safeParse(raw);
    if (!i.success) continue;
    const link = kiwiLink(i.data.bookingUrl);
    if (!link) continue;
    const back = i.data.inbound ?? null;
    out.push({
      pricePln: Math.round(i.data.price),
      airlines: [...new Set([...airlinesOf(i.data.outbound), ...(back ? airlinesOf(back) : [])])].slice(0, 4),
      from: i.data.outbound.from,
      to: i.data.outbound.to,
      departs: i.data.outbound.departureTime,
      arrives: i.data.outbound.arrivalTime,
      stops: stopsOf(i.data.outbound),
      returnDeparts: back?.departureTime ?? null,
      returnStops: back ? stopsOf(back) : null,
      bookingUrl: link,
    });
  }
  return out.sort((a, b) => a.pricePln - b.pricePln);
}

/**
 * An MCP answer comes as plain JSON or as server-sent events (`data: {...}` lines). Returns the JSON inside the tool's
 * first text block. A JSON-RPC error or `isError` is a refusal.
 */
export function parseMcpToolAnswer(body: string): unknown {
  const trimmed = body.trim();
  const payloads = trimmed.startsWith("{")
    ? [trimmed]
    : trimmed.split(/\r?\n/).filter((l) => l.startsWith("data:")).map((l) => l.slice(5).trim());
  for (const payload of payloads) {
    let message: unknown;
    try {
      message = JSON.parse(payload);
    } catch {
      continue;
    }
    if (typeof message !== "object" || message === null) continue;
    const m = message as { error?: unknown; result?: { isError?: unknown; content?: unknown } };
    if (m.error !== undefined) throw new FareSearchError("refused");
    if (!m.result) continue;
    if (m.result.isError === true) throw new FareSearchError("refused");
    const content = Array.isArray(m.result.content) ? m.result.content : [];
    const text = content.find((c: unknown) => typeof c === "object" && c !== null && (c as { type?: unknown }).type === "text") as { text?: unknown } | undefined;
    if (typeof text?.text !== "string") throw new FareSearchError("malformed");
    try {
      return JSON.parse(text.text);
    } catch {
      throw new FareSearchError("malformed");
    }
  }
  throw new FareSearchError("malformed");
}

type Fetch = typeof fetch;

/** Calls `tools/call` with the one fixed tool on Kiwi's MCP server. */
export class KiwiFareSearch implements FareSearch {
  constructor(private readonly baseUrl: string = KIWI_DEFAULT_URL, private readonly fetchImpl: Fetch = fetch) {}

  async search(query: FareQuery, signal: AbortSignal): Promise<FareOption[]> {
    let response: Response;
    try {
      response = await this.fetchImpl(this.baseUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/json, text/event-stream" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "search-flight", arguments: fareArguments(query) } }),
        signal,
        redirect: "error",
      });
    } catch {
      throw new FareSearchError("unavailable");
    }
    if (!response.ok) throw new FareSearchError(response.status === 429 || response.status === 403 ? "refused" : "unavailable");
    return fareOptions(parseMcpToolAnswer((await response.text()).slice(0, MAX_BODY)));
  }
}
