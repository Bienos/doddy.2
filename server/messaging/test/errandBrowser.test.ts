// The errand browser (decision 2026-11-29-doddy-does-more-on-his-own, step 4): its rules, and the research loop with a
// fake browser in place of Chromium. Nothing here starts a browser or reaches the network.
import assert from "node:assert/strict";
import { describe, test } from "node:test";
import {
  BROWSE_TOOL, checkPageUrl, pageResult, parseAction, refuseClick, refuseField,
  type BrowseAction, type BrowserSession, type ErrandBrowser, type PageView,
} from "../src/errands/browser.js";
import { MAX_BROWSE_ACTIONS, runResearch, type CardReply, type ErrandModelApi, type ResearchMessage, type ResearchTurn } from "../src/errands/researcher.js";

const publicDns = async () => ["93.184.216.34"];

describe("errand browser rules", () => {
  test("only public http(s) pages, checked by address and by what the host resolves to", async () => {
    assert.equal((await checkPageUrl("https://allegro.pl/listing?string=zmywarka", publicDns)).hostname, "allegro.pl");
    for (const bad of ["file:///etc/passwd", "https://127.0.0.1/", "http://10.0.0.5/admin", "https://localhost/", "https://user:pw@shop.example/",
      "https://shop.example:8443/", "javascript:alert(1)", "https://[::1]/"]) {
      await assert.rejects(checkPageUrl(bad, publicDns), Error, bad);
    }
    await assert.rejects(checkPageUrl("https://rebind.example/", async () => ["192.168.1.10"]), /private/);
    await assert.rejects(checkPageUrl("https://mixed.example/", async () => ["93.184.216.34", "169.254.169.254"]), /private/);
  });

  test("never presses buy, pay, order, sign-in or send, in Polish or English", () => {
    for (const t of ["Kup teraz", "Zapłać", "Zamów i zapłać", "Dodaj do koszyka", "Zaloguj się", "Buy now", "Add to cart", "Place order", "Sign in", "Checkout", "Wyślij"]) {
      assert.ok(refuseClick(t), t);
    }
    for (const t of ["Zmywarki 45 cm", "Następna strona", "Opinie", "Show more", "Specifications", "Kupony rabatowe"]) {
      assert.equal(refuseClick(t), undefined, t);
    }
  });

  test("types only into search boxes", () => {
    assert.equal(refuseField("search string szukaj"), undefined);
    assert.equal(refuseField("text q query"), undefined);
    for (const f of ["password pass", "text cc-number card", "email login", "tel phone", "text iban", "", "text name"]) {
      assert.ok(refuseField(f), f);
    }
  });

  test("the model's input is checked before anything runs", () => {
    assert.deepEqual(parseAction({ action: "open", url: "https://a.example" }), { action: "open", url: "https://a.example" });
    assert.deepEqual(parseAction({ action: "type", field: "Szukaj", text: "zmywarka", submit: true }), { action: "type", field: "Szukaj", text: "zmywarka", submit: true });
    assert.ok("refused" in parseAction({ action: "open" }));
    assert.ok("refused" in parseAction({ action: "download", url: "x" }));
    assert.ok("refused" in parseAction({ action: "click", text: "x".repeat(201) }));
    assert.equal(BROWSE_TOOL.name, "browse");
  });

  test("a page goes back with its address, title, text and links, cut to size", () => {
    const out = pageResult({ url: "https://a.example/p", title: "T", text: "x".repeat(20_000), links: Array.from({ length: 50 }, (_, i) => ({ text: `L${i}`, url: `https://a.example/${i}` })) });
    assert.match(out, /^Page: https:\/\/a\.example\/p\nTitle: T/);
    assert.ok(out.length < 15_000);
    assert.equal((out.match(/^- L/gm) ?? []).length, 40);
  });
});

class FakeSession implements BrowserSession {
  actions: BrowseAction[] = [];
  closed = false;
  async run(action: BrowseAction): Promise<PageView> {
    this.actions.push(action);
    if (action.action === "click" && action.text === "missing") throw new Error("no element");
    return { url: "https://shop.example/zmywarki", title: "Zmywarki", text: "Bosch 45 cm: 1749 zł", links: [{ text: "Bosch", url: "https://shop.example/p/1" }] };
  }
  async close() { this.closed = true; }
}
class FakeBrowser implements ErrandBrowser {
  session = new FakeSession();
  opened = 0;
  async open() { this.opened++; return this.session; }
}

const cardOk = (): CardReply => ({ kind: "ok", usage: { input_tokens: 10, output_tokens: 10 }, card: {
  answer: "Bosch 45 cm za 1749 zł.", sections: [], recommendation: null, budget: null, next: [],
  sources: [{ title: "Zmywarki", url: "https://shop.example/zmywarki", site: null }],
} as never });

class FakeApi implements ErrandModelApi {
  readonly model = "claude-opus-5-5";
  calls: ResearchTurn[][] = [];
  constructor(private readonly steps: ResearchMessage[]) {}
  async research(messages: ResearchTurn[]) { this.calls.push(structuredClone(messages)); const s = this.steps.shift(); if (!s) throw new Error("no step"); return s; }
  async card() { return cardOk(); }
}
const use = (id: string, input: unknown) => ({ type: "tool_use", id, name: "browse", input });
const m = (stop: string, content: { type: string; [k: string]: unknown }[]): ResearchMessage => ({ content, stop_reason: stop, usage: { input_tokens: 100, output_tokens: 20 } });
const task = { id: "00000000-0000-4000-8000-000000000009", words: "znajdź cichą zmywarkę 45 cm", brief: "Zmywarka 45 cm", language: "pl" };
const control = () => ({ deadline: new Date(Date.now() + 60_000), isCancelled: async () => false, cancelPollMs: 5, log: () => {} });

describe("research loop with the browser", () => {
  test("each browse call runs once and its page goes back as a tool result; the page counts as a source; the browser is closed", async () => {
    const browser = new FakeBrowser();
    const api = new FakeApi([
      m("tool_use", [{ type: "text", text: "Otwieram sklep." }, use("toolu_1", { action: "open", url: "https://shop.example/" }), use("toolu_2", { action: "click", text: "Kup teraz" }), use("toolu_3", { action: "click", text: "missing" })]),
      m("end_turn", [{ type: "text", text: "Bosch 45 cm: 1749 zł (https://shop.example/zmywarki)." }]),
    ]);
    const out = await runResearch(api, task, control(), undefined, browser);
    assert.equal(out.kind, "done", JSON.stringify(out));
    assert.equal(browser.opened, 1, "one browser for the errand");
    assert.deepEqual(browser.session.actions.map((a) => a.action), ["open", "click"], "the buy button never reaches the browser");
    assert.ok(browser.session.closed, "closed at the end");
    const second = api.calls[1]!;
    const results = (second[2] as unknown as { content: { tool_use_id: string; is_error?: boolean; content: string }[] }).content;
    assert.deepEqual(results.map((r) => [r.tool_use_id, r.is_error ?? false]), [["toolu_1", false], ["toolu_2", true], ["toolu_3", true]]);
    assert.match(results[0]!.content, /^Page: https:\/\/shop\.example\/zmywarki/);
    assert.match(results[1]!.content, /doesn't press buttons that buy/);
    if (out.kind === "done") assert.deepEqual(out.result.sources.map((s) => s.url), ["https://shop.example/zmywarki"], "a browsed page may be cited");
  });

  test("without a browser the tool_use stop is not answered: research ends with what it has", async () => {
    const api = new FakeApi([m("tool_use", [{ type: "text", text: "Notatki." }, use("toolu_1", { action: "open", url: "https://shop.example/" })])]);
    const out = await runResearch(api, task, control(), undefined, null);
    assert.equal(api.calls.length, 1);
    assert.notEqual(out.kind, "cancelled");
  });

  test("past the action limit each call is told so and the browser does nothing more", async () => {
    const browser = new FakeBrowser();
    const many = Array.from({ length: MAX_BROWSE_ACTIONS + 2 }, (_, i) => use(`toolu_${i}`, { action: "scroll" }));
    const api = new FakeApi([m("tool_use", many), m("end_turn", [{ type: "text", text: "Koniec." }])]);
    await runResearch(api, task, control(), undefined, browser);
    assert.equal(browser.session.actions.length, MAX_BROWSE_ACTIONS);
    const results = (api.calls[1]![2] as unknown as { content: { content: string }[] }).content;
    assert.match(results.at(-1)!.content, /limit for this task was reached/);
  });
});
