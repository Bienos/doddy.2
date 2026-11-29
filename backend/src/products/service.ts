import { z } from "zod";
import { AppError } from "../errors.js";
import { argumentDigest, type UsageLimiter } from "../policy.js";
import type { ReceiptStatus } from "../contracts.js";
import type { AskGate } from "../tools/askFirst.js";
import type { PrepareResult, RunResult, ToolReceipt } from "../tools/contracts.js";
import { ALLEGRO_TIMEOUT_MS, AllegroError, type AllegroClient, type ProductOffer } from "./allegro.js";

/**
 * `find_products` (decision 2026-11-29-doddy-does-more-on-his-own, shop APIs): Doddy searches shops' own APIs on his
 * server and says the best offers by voice. A read on the same ASK-01 gate as every server tool: the app asks for the
 * approval and uses it at once, because the user asked. Sources, each only when set up:
 *  - Allegro's offer search (`allegro.ts`, needs the owner's verified Allegro application);
 *  - Shopify's anonymous catalog through Shop MCP (`shopify/ucp.ts`, live mode).
 * Nothing is bought, carted or ordered here: each offer has its shop's own page, for a button in the app. The voice
 * agent hears names, prices and shops, never links.
 */

export const FIND_PRODUCTS_TOOL = "find_products";
export const MAX_OFFERS_SHOWN = 6;
const PRODUCTS_ACCOUNT = "shops";
const SHOP_TIMEOUT_MS = 8_000;

export const FindProductsInput = z
  .object({
    query: z.string().trim().min(2).max(80),
    max_price_pln: z.number().int().min(1).max(1_000_000).optional(),
  })
  .strict();
export type FindProductsArgs = z.infer<typeof FindProductsInput>;

/** Shopify's catalog, as `ShopifyUcpService.search` answers it, narrowed to what this tool reads. */
export interface ShopCatalogSearch {
  search(body: { query: string }): Promise<{
    products: Array<{ title: string; variants: Array<{ title: string; merchant: string; priceMinor: number; currency: string; available: boolean; productURL: string | null }> }>;
  }>;
}

export interface ProductsDeps {
  ask: AskGate;
  limiter: UsageLimiter;
  mode: "mock" | "live";
  now: () => number;
  allegro: AllegroClient | null;
  shopify: ShopCatalogSearch | null;
}

type Receipt = (operation: "read", tool: string, status: ReceiptStatus, summary: string, errorCode: string | null, providerReference: string | null) => Promise<ToolReceipt>;

const parse = (raw: unknown): FindProductsArgs => {
  const result = FindProductsInput.safeParse(raw);
  if (!result.success) {
    const issue = result.error.issues[0];
    throw new AppError("invalid_request", { message: issue ? `${issue.path.join(".") || "arguments"}: ${issue.message}` : "The request was not valid." });
  }
  return result.data;
};

/** "149,99 zł", the way Polish shops write it; another currency keeps its code. */
export const money = (amountMinor: number, currency: string) => {
  const value = (amountMinor / 100).toFixed(2).replace(".", ",");
  return currency === "PLN" ? `${value} zł` : `${value} ${currency}`;
};

/** Shopify's products as offers: available variants on an https page only, one per product. */
export function shopifyOffers(products: Awaited<ReturnType<ShopCatalogSearch["search"]>>["products"]): ProductOffer[] {
  const out: ProductOffer[] = [];
  for (const product of products) {
    const variant = product.variants.find((v) => v.available && v.productURL && v.productURL.startsWith("https://"));
    if (!variant || !variant.productURL) continue;
    out.push({ source: "Shopify", shop: variant.merchant || "Shopify", title: product.title, priceMinor: variant.priceMinor, currency: variant.currency,
      deliveryMinor: null, url: variant.productURL });
  }
  return out;
}

/** The offers to say: within the limit (in złoty only), cheapest first counting known delivery, at most six. */
export function chooseOffers(offers: ProductOffer[], maxPricePln?: number): ProductOffer[] {
  return offers
    .filter((o) => o.priceMinor > 0 && (maxPricePln === undefined || (o.currency === "PLN" && o.priceMinor <= maxPricePln * 100)))
    .sort((a, b) => a.priceMinor + (a.deliveryMinor ?? 0) - (b.priceMinor + (b.deliveryMinor ?? 0)))
    .slice(0, MAX_OFFERS_SHOWN);
}

/** What the voice agent hears: names, prices and shops, numbered, with no link. */
export function offersText(args: FindProductsArgs, offers: ProductOffer[], unavailable: string[]): string {
  const missing = unavailable.length > 0 ? ` ${unavailable.join(" and ")} couldn't be searched this time.` : "";
  if (offers.length === 0) {
    return `No offers found for "${args.query}"${args.max_price_pln ? ` up to ${args.max_price_pln} zł` : ""}.${missing} Nothing was bought.`;
  }
  const lines = offers.map((o, i) => {
    const delivery = o.deliveryMinor === null ? "" : o.deliveryMinor === 0 ? ", free delivery" : `, delivery from ${money(o.deliveryMinor, o.currency)}`;
    return `${i + 1}. ${o.title.slice(0, 120)}: ${money(o.priceMinor, o.currency)}${delivery} (${o.shop})`;
  });
  return `Offers for "${args.query}", cheapest first (prices as the shops show them now):\n${lines.join("\n")}\n`
    + `Each offer's page is a button in the app.${missing} Nothing was bought: the user buys in the shop themselves.`;
}

export class ProductsService {
  constructor(private readonly deps: ProductsDeps) {}

  private sources(): string[] {
    return [...(this.deps.allegro?.isConfigured() ? ["Allegro"] : []), ...(this.deps.shopify ? ["Shopify"] : [])];
  }

  private async requireSource(receipt: Receipt): Promise<void> {
    if (this.sources().length > 0) return;
    const message = "Shop search isn't set up on this server yet.";
    throw new AppError("live_not_configured", { message, receipt: await receipt("read", FIND_PRODUCTS_TOOL, "blocked", `Not done: ${message}`, "live_not_configured", null) });
  }

  async prepare(userId: string, raw: Record<string, unknown>, receipt: Receipt): Promise<PrepareResult> {
    const args = parse(raw);
    await this.deps.limiter.reserveRequest(userId, this.deps.now());
    await this.requireSource(receipt);
    const { approvalId, expiresAt } = await this.deps.ask.issue({ userId, tool: FIND_PRODUCTS_TOOL, accountId: PRODUCTS_ACCOUNT, argsDigest: argumentDigest(args) });
    return {
      mode: this.deps.mode, tool: FIND_PRODUCTS_TOOL, approvalId, expiresAt: new Date(expiresAt).toISOString(),
      preview: {
        title: "Search the shops?",
        lines: [`“${args.query}”${args.max_price_pln ? `, up to ${args.max_price_pln} zł` : ""} in ${this.sources().join(" and ")}`,
          "The search words go to Doddy's server and the shops. Nothing is bought."],
        confirmLabel: "Yes, search",
      },
    };
  }

  async run(userId: string, request: { arguments: Record<string, unknown>; approvalId?: string | undefined }, receipt: Receipt): Promise<RunResult> {
    const { ask, limiter, now, mode } = this.deps;
    const args = parse(request.arguments);
    await limiter.reserveRequest(userId, now());
    await this.requireSource(receipt);
    const binding = { userId, tool: FIND_PRODUCTS_TOOL, accountId: PRODUCTS_ACCOUNT, argsDigest: argumentDigest(args) };
    const unasked = async () => new AppError("capability_disabled", { message: "Doddy has to ask first: this needs the user's yes on the card.",
      receipt: await receipt("read", FIND_PRODUCTS_TOOL, "blocked", "Not done: Doddy didn't have a yes for this.", "ask_first_required", null) });
    if (!(await ask.allows(binding, request.approvalId, "check"))) throw await unasked();
    try {
      await limiter.reserveToolRun(userId, now());
    } catch (error) {
      if (error instanceof AppError) throw new AppError("quota_exceeded", { message: "Today's shop search limit was reached.", receipt: await receipt("read", FIND_PRODUCTS_TOOL, "blocked", "Not done: today's limit was reached.", error.code, null) });
      throw error;
    }
    return limiter.withSlot(userId, async () => {
      if (!(await ask.allows(binding, request.approvalId, "use"))) throw await unasked();
      const searches: Array<{ name: string; run: Promise<ProductOffer[]> }> = [];
      if (this.deps.allegro?.isConfigured()) {
        searches.push({ name: "Allegro", run: this.deps.allegro.search({ phrase: args.query, maxPricePln: args.max_price_pln, signal: AbortSignal.timeout(ALLEGRO_TIMEOUT_MS) }) });
      }
      if (this.deps.shopify) {
        const shopify = this.deps.shopify;
        searches.push({ name: "Shopify", run: withTimeout(shopify.search({ query: args.query }), SHOP_TIMEOUT_MS).then((r) => shopifyOffers(r.products)) });
      }
      const settled = await Promise.allSettled(searches.map((s) => s.run));
      const unavailable = searches.filter((_, i) => settled[i]!.status === "rejected").map((s) => s.name);
      if (unavailable.length === searches.length) {
        const notVerified = settled.some((r) => r.status === "rejected" && r.reason instanceof AllegroError && r.reason.code === "not_verified");
        const message = notVerified ? "Allegro hasn't opened its offer search to Doddy yet." : "The shops couldn't be reached. Nothing is shown instead.";
        throw new AppError("provider_unavailable", { message, receipt: await receipt("read", FIND_PRODUCTS_TOOL, "failed", message, "provider_unavailable", null) });
      }
      const all = settled.flatMap((r) => (r.status === "fulfilled" ? r.value : []));
      const offers = chooseOffers(all, args.max_price_pln);
      const summary = offers.length > 0 ? `Searched the shops: ${offers.length} offer${offers.length === 1 ? "" : "s"}.` : "Searched the shops: no offers found.";
      const r = await receipt("read", FIND_PRODUCTS_TOOL, "succeeded", summary, null, null);
      const links = offers.map((o) => ({ title: `${money(o.priceMinor, o.currency)}, ${o.title}`.slice(0, 160), url: o.url }));
      return { mode, tool: FIND_PRODUCTS_TOOL, text: offersText(args, offers, unavailable), count: offers.length, truncated: all.length > offers.length,
        ...(links.length > 0 ? { links } : {}), receipt: r };
    });
  }
}

function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("timeout")), ms);
    promise.then((v) => { clearTimeout(timer); resolve(v); }, (e) => { clearTimeout(timer); reject(e); });
  });
}
