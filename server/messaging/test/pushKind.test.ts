import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { pushData } from "../src/outbox.js";
import { ADJUSTABLE_PUSH_CATEGORY, alertPayload } from "../src/providers/apns.js";

describe("what a tap on a push opens", () => {
  it("a finished call's push says only its kind", () => {
    assert.deepEqual(pushData("call-result:6f1c2a9e-0000-4000-8000-000000000000"), { kind: "call-result" });
    // Never the attempt, the case or any words: the payload is readable on the Lock Screen.
    assert.deepEqual(Object.keys(pushData("call-result:abc")!), ["kind"]);
  });

  it("a finished task or file opens Messages, by kind only", () => {
    assert.deepEqual(pushData("errand-result:6f1c2a9e-0000-4000-8000-000000000000"), { kind: "errand-result" });
    assert.deepEqual(pushData("file-watch:abc"), { kind: "file-ready" });
    assert.deepEqual(Object.keys(pushData("errand-result:abc")!), ["kind"]);
  });

  it("a radar story's push opens On my radar, by kind only (decision 2026-11-13-radar-fixes)", () => {
    const key = "radar:6f1c2a9e-0000-4000-8000-000000000000:7a2d3b0f-0000-4000-8000-000000000000";
    assert.deepEqual(pushData(key), { kind: "radar" });
    // Never the alert, the follow, the story or the words.
    assert.deepEqual(Object.keys(pushData(key)!), ["kind"]);
    // A radar push doesn't wake the app: the list is read when On my radar opens.
    assert.deepEqual(alertPayload({ title: "Doddy", body: "x" }, { kind: "radar" }), {
      aps: { alert: { title: "Doddy", body: "x" }, sound: "default" }, doddy: { kind: "radar" },
    });
  });

  it("a deal watch's push opens Shopping, by kind only (decision 2026-11-13-leaflet-results-and-deal-watches)", () => {
    const key = "deal-watch:6f1c2a9e-0000-4000-8000-000000000000:0123456789abcdef0123456789abcdef";
    assert.deepEqual(pushData(key), { kind: "deal-watch" });
    // Never the watch, the item, the shop or the price; it doesn't wake the app (the matches are read when it opens).
    assert.deepEqual(Object.keys(pushData(key)!), ["kind"]);
    assert.deepEqual(alertPayload({ title: "Doddy", body: "x" }, { kind: "deal-watch" }), {
      aps: { alert: { title: "Doddy", body: "x" }, sound: "default" }, doddy: { kind: "deal-watch" },
    });
  });

  it("every other push carries nothing extra", () => {
    for (const key of [undefined, "", "news:2026-11-05", "call-results", "xcall-result:1", "xerrand-result:1", "file-watches",
      "radars:1", "xradar:1", "deal-watches:1", "xdeal-watch:1", "watch-triggered:1"]) {
      assert.equal(pushData(key), undefined, String(key));
    }
  });
});

describe("an unasked push carries the gate's reason code and whether Less like this applies (DOD-10, DOD-11)", () => {
  const alert = { title: "Doddy", body: "x" };
  it("adds the fixed code and the adjustable flag next to the kind, and nothing else", () => {
    assert.deepEqual(pushData("fare-watch:abc", "fare_below_typical"), { kind: "fare-watch", reason: "fare_below_typical", adjustable: true });
    assert.deepEqual(pushData("radar:a:b", "story_on_topic"), { kind: "radar", reason: "story_on_topic", adjustable: true });
    assert.deepEqual(pushData("deal-watch:a:b", "deal_found"), { kind: "deal-watch", reason: "deal_found", adjustable: true });
    // A result the person waits for carries its code, but Less like this never applies to it.
    assert.deepEqual(pushData("errand-result:abc", "task_done"), { kind: "errand-result", reason: "task_done", adjustable: false });
    assert.deepEqual(pushData("radar:a:b", "radar_summary"), { kind: "radar", reason: "radar_summary", adjustable: false });
    assert.deepEqual(Object.keys(pushData("fare-watch:abc", "fare_below_limit")!), ["kind", "reason", "adjustable"]);
    // A price watch's push gets its kind only together with its code; without one it still carries nothing.
    assert.deepEqual(pushData("watch-triggered:abc", "price_below_limit"), { kind: "price-watch", reason: "price_below_limit", adjustable: true });
    assert.deepEqual(pushData("watch-stopped:abc", "watch_stopped"), { kind: "price-watch", reason: "watch_stopped", adjustable: true });
    assert.equal(pushData("watch-triggered:abc"), undefined);
    assert.equal(pushData("watch-triggered:abc", "nope"), undefined);
  });

  it("a code outside the server's list, or no code, adds nothing; no kind means no payload at all", () => {
    for (const reason of [undefined, null, "", "constructor", "toString", "fare below limit", "Fare_below_limit"]) {
      assert.deepEqual(pushData("fare-watch:abc", reason), { kind: "fare-watch" }, String(reason));
    }
    assert.equal(pushData("news:2026-11-05", "story_on_topic"), undefined);
    assert.equal(pushData(undefined, "deal_found"), undefined);
  });

  it("only an adjustable push names the category with Less like this and Why this?", () => {
    assert.deepEqual(alertPayload(alert, pushData("fare-watch:abc", "fare_below_typical")), {
      aps: { alert, sound: "default", category: ADJUSTABLE_PUSH_CATEGORY },
      doddy: { kind: "fare-watch", reason: "fare_below_typical", adjustable: true },
    });
    assert.deepEqual(alertPayload(alert, pushData("errand-result:abc", "task_done")), {
      aps: { alert, sound: "default", "content-available": 1 },
      doddy: { kind: "errand-result", reason: "task_done", adjustable: false },
    });
    assert.equal(ADJUSTABLE_PUSH_CATEGORY, "DODDY_ADJUSTABLE_PUSH", "the app registers this exact identifier (DoddyCore ServerPushHint)");
  });
});

describe("a finished task's or file's push wakes the app to save the result (12 Nov 2026)", () => {
  const alert = { title: "Doddy", body: "Gotowe." };
  it("adds content-available to the alert for a task or a file, and only for them", () => {
    assert.deepEqual(alertPayload(alert, { kind: "errand-result" }), {
      aps: { alert, sound: "default", "content-available": 1 }, doddy: { kind: "errand-result" },
    });
    assert.deepEqual(alertPayload(alert, { kind: "file-ready" }), {
      aps: { alert, sound: "default", "content-available": 1 }, doddy: { kind: "file-ready" },
    });
    assert.deepEqual(alertPayload(alert, { kind: "call-result" }), { aps: { alert, sound: "default" }, doddy: { kind: "call-result" } });
    assert.deepEqual(alertPayload(alert), { aps: { alert, sound: "default" } });
  });
});
