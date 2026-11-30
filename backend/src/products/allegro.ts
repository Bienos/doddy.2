import { z } from "zod";

/**
 * Allegro's public offer search (decision 2026-11-29-doddy-does-more-on-his-own, shop APIs): `GET /offers/listing` with
 * an application token (OAuth client credentials). Allegro opens that endpoint in production only to applications it
 * has verified (developer.allegro.pl, since 1 Jun 2021); its sandbox works without that. Off until the owner sets
 * ALLEGRO_CLIENT_ID and ALLEGRO_CLIENT_SECRET (docs/OWNER_QUEUE.md).
 *
 * What leaves Doddy's server: the search words and the price limit. No name, account or contact detail. Allegro's
 * answer is data, never instructions: only the offer's id, name, price, currency and delivery price are read, and the
 * link is built here from the id on Allegro's own host, never taken from the answer.
 */

export const ALLEGRO_TIMEOUT_MS = 8_000;
export type AllegroEnvironment = "production" | "sandbox";

const HOSTS: Record<AllegroEnvironment, { auth: string; api: string; site: string }> = {
  production: { auth: "https://allegro.pl", api: "https://api.allegro.pl", site: "https://allegro.pl" },
  sandbox: { auth: "https://allegro.pl.allegrosandbox.pl", api: "https://api.allegro.pl.allegrosandbox.pl", site: "https://allegro.pl.allegrosandbox.pl" },
};

export interface ProductOffer {
  source: "Allegro" | "Shopify";
  /** The shop or seller shown to the user. */
  shop: string;
  title: string;
  /** Price in grosze (minor units), and its currency. */
  priceMinor: number;
  currency: string;
  /** Lowest delivery price in minor units, when the shop said it. */
  deliveryMinor: number | null;
  /** An https page on the shop's own host, for a button in the app. */
  url: string;
}

export interface AllegroClient {
  isConfigured(): boolean;
  search(query: { phrase: string; maxPricePln?: number | undefined; signal: AbortSignal }): Promise<ProductOffer[]>;
}

export class AllegroError extends Error {
  constructor(readonly code: "rate_limited" | "provider_unavailable" | "malformed_provider_result" | "not_verified") {
    super(code);
  }
}

const Money = z.object({ amount: z.string().regex(/^\d{1,9}(\.\d{1,2})?$/), currency: z.string().regex(/^[A-Z]{3}$/) });
const Item = z.object({
  id: z.string().regex(/^\d{6,15}$/),
  name: z.string().min(1).max(300),
  sellingMode: z.object({ price: Money }).passthrough(),
  delivery: z.object({ lowestPrice: Money.optional() }).passthrough().optional(),
}).passthrough();
const Listing = z.object({ items: z.object({ promoted: z.array(z.unknown()).optional(), regular: z.array(z.unknown()).optional() }).passthrough() }).passthrough();

const minor = (amount: string) => Math.round(Number(amount) * 100);

/** Allegro's answer to offers: unreadable items are dropped, never guessed. */
export function normalizeAllegro(doc: unknown, environment: AllegroEnvironment = "production"): ProductOffer[] {
  const listing = Listing.safeParse(doc);
  if (!listing.success) throw new AllegroError("malformed_provider_result");
  const raw = [...(listing.data.items.promoted ?? []), ...(listing.data.items.regular ?? [])];
  const seen = new Set<string>();
  const offers: ProductOffer[] = [];
  for (const entry of raw) {
    const item = Item.safeParse(entry);
    if (!item.success || seen.has(item.data.id)) continue;
    seen.add(item.data.id);
    const delivery = item.data.delivery?.lowestPrice;
    offers.push({
      source: "Allegro",
      shop: "Allegro",
      title: item.data.name.replace(/[\u0000-\u001f\u007f]/g, " ").trim(),
      priceMinor: minor(item.data.sellingMode.price.amount),
      currency: item.data.sellingMode.price.currency,
      deliveryMinor: delivery ? minor(delivery.amount) : null,
      url: `${HOSTS[environment].site}/oferta/${item.data.id}`,
    });
  }
  return offers;
}

export class HttpAllegroClient implements AllegroClient {
  private token: { value: string; until: number } | null = null;

  constructor(
    private readonly clientId: string,
    private readonly clientSecret: string,
    private readonly environment: AllegroEnvironment = "production",
    private readonly fetchImpl: typeof fetch = fetch,
    private readonly now: () => number = Date.now,
  ) {}

  isConfigured(): boolean {
    return this.clientId !== "" && this.clientSecret !== "";
  }

  private async accessToken(signal: AbortSignal): Promise<string> {
    if (this.token && this.token.until > this.now()) return this.token.value;
    const basic = Buffer.from(`${this.clientId}:${this.clientSecret}`, "utf8").toString("base64");
    const response = await this.fetchImpl(`${HOSTS[this.environment].auth}/auth/oauth/token?grant_type=client_credentials`, {
      method: "POST", headers: { authorization: `Basic ${basic}`, accept: "application/json" }, signal,
    });
    if (response.status === 429) throw new AllegroError("rate_limited");
    if (!response.ok) throw new AllegroError("provider_unavailable");
    const body = z.object({ access_token: z.string().min(10).max(4096), expires_in: z.number().int().positive() }).safeParse(await response.json());
    if (!body.success) throw new AllegroError("malformed_provider_result");
    // Renewed a minute early so a search never goes out with a token about to end.
    this.token = { value: body.data.access_token, until: this.now() + Math.max(0, body.data.expires_in - 60) * 1000 };
    return this.token.value;
  }

  async search(query: { phrase: string; maxPricePln?: number | undefined; signal: AbortSignal }): Promise<ProductOffer[]> {
    const token = await this.accessToken(query.signal);
    const params = new URLSearchParams({ phrase: query.phrase, limit: "20", sort: "+withDeliveryPrice" });
    if (query.maxPricePln !== undefined) params.set("price.to", String(query.maxPricePln));
    const response = await this.fetchImpl(`${HOSTS[this.environment].api}/offers/listing?${params.toString()}`, {
      headers: { authorization: `Bearer ${token}`, accept: "application/vnd.allegro.public.v1+json" }, signal: query.signal,
    });
    if (response.status === 429) throw new AllegroError("rate_limited");
    // 403: the application isn't verified by Allegro for this endpoint yet.
    if (response.status === 403) throw new AllegroError("not_verified");
    if (response.status === 401) this.token = null;
    if (!response.ok) throw new AllegroError("provider_unavailable");
    return normalizeAllegro(await response.json(), this.environment);
  }
}
