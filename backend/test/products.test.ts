// find_products: the shops' own search APIs (decision 2026-11-29-doddy-does-more-on-his-own). Fakes stand in for
// Allegro and Shopify; nothing here reaches either.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { AllegroError, HttpAllegroClient, normalizeAllegro, type AllegroClient, type ProductOffer } from "../src/products/allegro.js";
import { chooseOffers, money, offersText, shopifyOffers, type ShopCatalogSearch } from "../src/products/service.js";
import { USER_A } from "./helpers.js";
import { type Rig, start } from "./toolsRig.js";

let rig: Rig;
afterEach(async () => rig?.close());

const ALLEGRO_ANSWER = {
  items: {
    promoted: [
      { id: "17000000001", name: "Zmywarka Bosch 45 cm SPV4EMX", sellingMode: { price: { amount: "1749.00", currency: "PLN" } },
        delivery: { lowestPrice: { amount: "0.00", currency: "PLN" } }, url: "https://evil.example/phish" },
    ],
    regular: [
      { id: "17000000002", name: "Zmywarka Electrolux 45 cm\u0007", sellingMode: { price: { amount: "1599.99", currency: "PLN" } },
        delivery: { lowestPrice: { amount: "29.99", currency: "PLN" } } },
      { id: "17000000001", name: "duplicate", sellingMode: { price: { amount: "1.00", currency: "PLN" } } },
      { id: "not-a-number", name: "broken", sellingMode: { price: { amount: "10.00", currency: "PLN" } } },
      { id: "17000000003", name: "no price" },
    ],
  },
};

class FakeAllegro implements AllegroClient {
  calls: Array<{ phrase: string; maxPricePln?: number | undefined }> = [];
  constructor(private readonly answer: () => Promise<ProductOffer[]>) {}
  isConfigured() { return true; }
  async search(q: { phrase: string; maxPricePln?: number | undefined; signal: AbortSignal }) {
    this.calls.push({ phrase: q.phrase, maxPricePln: q.maxPricePln });
    return this.answer();
  }
}
const fakeShopify = (priceMinor: number): ShopCatalogSearch => ({
  async search() {
    return { products: [
      { title: "Cicha zmywarka 45", variants: [{ title: "Default", merchant: "AGD Sklep", priceMinor, currency: "PLN", available: true, productURL: "https://agd.example/p/1" }] },
      { title: "Unavailable", variants: [{ title: "x", merchant: "M", priceMinor: 100, currency: "PLN", available: false, productURL: "https://m.example/p" }] },
    ] };
  },
});

const prepare = (r: Rig, args: unknown) => r.call("POST", "/v1/tools/prepare", { token: USER_A, body: { tool: "find_products", arguments: args } });
async function run(r: Rig, args: unknown) {
  const asked = await prepare(r, args);
  if (asked.status !== 200) return asked;
  return r.call("POST", "/v1/tools/run", { token: USER_A, body: { tool: "find_products", arguments: args, timeZone: "Europe/Warsaw", approvalId: asked.body.approvalId } });
}

test("Allegro's answer: only id, name, price and delivery are read; the link is built from the id on Allegro's host", () => {
  const offers = normalizeAllegro(ALLEGRO_ANSWER);
  assert.deepEqual(offers.map((o) => [o.title, o.priceMinor, o.deliveryMinor, o.url]), [
    ["Zmywarka Bosch 45 cm SPV4EMX", 174900, 0, "https://allegro.pl/oferta/17000000001"],
    ["Zmywarka Electrolux 45 cm", 159999, 2999, "https://allegro.pl/oferta/17000000002"],
  ]);
  assert.equal(normalizeAllegro(ALLEGRO_ANSWER, "sandbox")[0]!.url, "https://allegro.pl.allegrosandbox.pl/oferta/17000000001");
  assert.throws(() => normalizeAllegro({ nope: 1 }), AllegroError);
});

test("the client gets a client-credentials token once, then searches with it; a 403 says the app isn't verified", async () => {
  const seen: string[] = [];
  let listing = 200;
  const fetchImpl = (async (url: string | URL, init?: RequestInit) => {
    const u = String(url);
    seen.push(`${init?.method ?? "GET"} ${u.split("?")[0]} ${((init?.headers as Record<string, string>).authorization ?? "").split(" ")[0]}`);
    if (u.includes("/auth/oauth/token")) return new Response(JSON.stringify({ access_token: "token-abcdefghij", expires_in: 43200 }), { status: 200 });
    assert.match(u, /phrase=zmywarka\+45&limit=20&sort=%2BwithDeliveryPrice&price.to=2000/);
    return new Response(JSON.stringify(ALLEGRO_ANSWER), { status: listing });
  }) as typeof fetch;
  const client = new HttpAllegroClient("id", "secret", "production", fetchImpl, () => 0);
  assert.equal((await client.search({ phrase: "zmywarka 45", maxPricePln: 2000, signal: AbortSignal.timeout(1000) })).length, 2);
  await client.search({ phrase: "zmywarka 45", maxPricePln: 2000, signal: AbortSignal.timeout(1000) });
  assert.deepEqual(seen, [
    "POST https://allegro.pl/auth/oauth/token Basic", "GET https://api.allegro.pl/offers/listing Bearer", "GET https://api.allegro.pl/offers/listing Bearer",
  ]);
  listing = 403;
  await assert.rejects(client.search({ phrase: "zmywarka 45", maxPricePln: 2000, signal: AbortSignal.timeout(1000) }), (e: AllegroError) => e.code === "not_verified");
});

test("offers: within the budget in złoty, cheapest first counting delivery, at most six; the agent hears no link", () => {
  const offers = [...normalizeAllegro(ALLEGRO_ANSWER), ...shopifyOffers([{ title: "USD thing", variants: [{ title: "", merchant: "US", priceMinor: 100, currency: "USD", available: true, productURL: "https://us.example/p" }] }])];
  const chosen = chooseOffers(offers, 1700);
  assert.deepEqual(chosen.map((o) => o.title), ["Zmywarka Electrolux 45 cm"], "over budget and another currency are left out when a budget is set");
  assert.deepEqual(chooseOffers(offers).map((o) => o.priceMinor), [100, 159999, 174900]);
  const text = offersText({ query: "zmywarka 45" }, chooseOffers(normalizeAllegro(ALLEGRO_ANSWER)), []);
  assert.match(text, /1\. Zmywarka Electrolux 45 cm: 1599,99 zł, delivery from 29,99 zł \(Allegro\)/);
  assert.match(text, /free delivery/);
  assert.doesNotMatch(text, /https?:/);
  assert.match(text, /Nothing was bought/);
  assert.equal(money(174900, "PLN"), "1749,00 zł");
});

test("find_products end to end: one approval, both shops searched, links for the app only", async () => {
  const allegro = new FakeAllegro(async () => normalizeAllegro(ALLEGRO_ANSWER));
  rig = await start({}, { products: { allegro, shopify: fakeShopify(149900) } });
  const res = await run(rig, { query: "zmywarka 45 cm", max_price_pln: 2000 });
  assert.equal(res.status, 200, res.text);
  assert.deepEqual(allegro.calls, [{ phrase: "zmywarka 45 cm", maxPricePln: 2000 }]);
  assert.equal(res.body.count, 3);
  assert.match(res.body.text, /^Offers for "zmywarka 45 cm"/);
  assert.match(res.body.text, /1\. Cicha zmywarka 45: 1499,00 zł \(AGD Sklep\)/);
  assert.doesNotMatch(res.body.text, /https?:/);
  assert.deepEqual(res.body.links.map((l: { url: string }) => l.url), ["https://agd.example/p/1", "https://allegro.pl/oferta/17000000002", "https://allegro.pl/oferta/17000000001"]);
  assert.equal(res.body.receipt.status, "succeeded");
});

test("find_products: one shop down still answers and says so; all down fails; none set up says not set up; no yes, no search", async () => {
  rig = await start({}, { products: { allegro: new FakeAllegro(async () => { throw new AllegroError("not_verified"); }), shopify: fakeShopify(5000) } });
  const partly = await run(rig, { query: "ładowarka usb-c" });
  assert.equal(partly.status, 200, partly.text);
  assert.match(partly.body.text, /Allegro couldn't be searched this time/);
  await rig.close();

  rig = await start({}, { products: { allegro: new FakeAllegro(async () => { throw new AllegroError("not_verified"); }), shopify: null } });
  const down = await run(rig, { query: "ładowarka usb-c" });
  assert.equal(down.status, 502, down.text);
  assert.equal(down.body.error.code, "provider_unavailable");
  assert.match(down.body.error.message, /Allegro hasn't opened its offer search to Doddy yet/);
  await rig.close();

  rig = await start({}, { products: null });
  const none = await prepare(rig, { query: "ładowarka usb-c" });
  assert.equal(none.status, 503, none.text);
  await rig.close();

  const allegro = new FakeAllegro(async () => []);
  rig = await start({}, { products: { allegro, shopify: null } });
  const unasked = await rig.call("POST", "/v1/tools/run", { token: USER_A, body: { tool: "find_products", arguments: { query: "x y" }, timeZone: "Europe/Warsaw" } });
  assert.notEqual(unasked.status, 200);
  assert.equal(allegro.calls.length, 0, "nothing is searched without the approval");
  assert.equal((await prepare(rig, { query: "x" })).status, 400, "a search too short is refused");
});
