import assert from "node:assert/strict";
import { test } from "node:test";
import { retryDelayMs } from "../src/db.js";
import { Store } from "../src/store.js";

const DAY = "day:2026-12-05";

test("a reservation bigger than the limit takes nothing, on a new counter and on one in use", async () => {
  const store = await Store.memoryForTests();
  try {
    assert.equal(await store.reserveUsage([{ counter: "fresh", period: DAY, limit: 3 }], 4), false);
    assert.equal(await store.usage("fresh", DAY), 0, "no row was written for the refused first reservation");

    assert.equal(await store.reserveUsage([{ counter: "used", period: DAY, limit: 3 }], 2), true);
    assert.equal(await store.reserveUsage([{ counter: "used", period: DAY, limit: 3 }], 2), false);
    assert.equal(await store.usage("used", DAY), 2);
    assert.equal(await store.reserveUsage([{ counter: "used", period: DAY, limit: 3 }], 1), true, "exactly up to the limit is allowed");
    assert.equal(await store.usage("used", DAY), 3);

    // Counting-only counters pass the largest safe integer as their limit, beyond a Postgres integer.
    assert.equal(await store.reserveUsage([{ counter: "uncapped", period: DAY, limit: Number.MAX_SAFE_INTEGER }], 1), true);
    assert.equal(await store.reserveUsage([{ counter: "uncapped", period: DAY, limit: Number.MAX_SAFE_INTEGER }], 1), true);
    assert.equal(await store.usage("uncapped", DAY), 2);
  } finally {
    await store.close();
  }
});

test("a reservation over several counters is all or nothing when a later counter is full", async () => {
  const store = await Store.memoryForTests();
  try {
    assert.equal(await store.reserveUsage([{ counter: "service:calls", period: DAY, limit: 1 }], 1), true);
    assert.equal(await store.reserveUsage([{ counter: "user:a", period: DAY, limit: 10 }], 1), true);

    const allowed = await store.reserveUsage(
      [
        { counter: "user:a", period: DAY, limit: 10 },
        { counter: "service:calls", period: DAY, limit: 1 },
      ],
      1,
    );
    assert.equal(allowed, false);
    assert.equal(await store.usage("user:a", DAY), 1, "the first counter was given back");
    assert.equal(await store.usage("service:calls", DAY), 1);

    const fresh = await store.reserveUsage(
      [
        { counter: "user:b", period: DAY, limit: 10 },
        { counter: "service:calls", period: DAY, limit: 1 },
      ],
      1,
    );
    assert.equal(fresh, false);
    assert.equal(await store.usage("user:b", DAY), 0, "a counter first written by the refused call is back at zero");
  } finally {
    await store.close();
  }
});

test("many reservations at once against one counter never pass its limit", async () => {
  const store = await Store.memoryForTests();
  try {
    const limit = 7;
    const results = await Promise.all(
      Array.from({ length: 25 }, (_, i) =>
        store.reserveUsage(
          [
            { counter: `user:${i % 3}`, period: DAY, limit: 100 },
            { counter: "service:ask", period: DAY, limit },
          ],
          1,
        ),
      ),
    );
    assert.equal(results.filter(Boolean).length, limit);
    assert.equal(await store.usage("service:ask", DAY), limit);
    const perUser = await Promise.all([0, 1, 2].map((u) => store.usage(`user:${u}`, DAY)));
    assert.equal(perUser.reduce((a, b) => a + b, 0), limit, "refused calls left no per-user units behind");
  } finally {
    await store.close();
  }
});

test("releaseUsage gives units back and floors at zero", async () => {
  const store = await Store.memoryForTests();
  try {
    assert.equal(await store.reserveUsage([{ counter: "spend", period: DAY, limit: 10 }], 3), true);
    await store.releaseUsage([{ counter: "spend", period: DAY }], 2);
    assert.equal(await store.usage("spend", DAY), 1);
    await store.releaseUsage([{ counter: "spend", period: DAY }], 5);
    assert.equal(await store.usage("spend", DAY), 0);
    await store.releaseUsage([{ counter: "never", period: DAY }], 1);
    assert.equal(await store.usage("never", DAY), 0, "releasing a counter that was never reserved changes nothing");
  } finally {
    await store.close();
  }
});

test("serialization retries wait a short, growing, random time", () => {
  assert.equal(retryDelayMs(1, () => 0), 0);
  assert.equal(retryDelayMs(1, () => 0.999), 4);
  assert.equal(retryDelayMs(2, () => 0.999), 9);
  assert.equal(retryDelayMs(4, () => 0.999), 39);
  assert.equal(retryDelayMs(10, () => 0.999), 49, "capped at 50 ms");
});
