import { purgeExpiredSessions, sweepPhoneAgentOrphans } from "./calls.js";
import { pruneCallbackRoutes } from "./callbacks.js";
import { DEFAULT_ABUSE_LIMITS, type AbuseLimits } from "./config.js";
import type { TextCipher } from "./crypto.js";
import { pruneCounters } from "./dailyCounters.js";
import type { Db } from "./db.js";
import { DIGEST_BATCH, pruneNews, runDueDigests, type NewsDeps } from "./news/digest.js";
import { pruneRadarHits, runRadarPass, type RadarContext } from "./news/radar.js";
import type { QuietHours } from "./quietHours.js";
import { pruneNewsCache } from "./news/sources.js";
import { dispatchDue, reconcileUnknownSms } from "./outbox.js";
import { DELETE_AFTER_HOURS_DEFAULT, deleteAfterMinutes, pruneDeletions, runDueDeletions } from "./providerRecords.js";
import type { PushSender, RecordDeleter, SmsSender } from "./providers/types.js";
import { placeDueCall, pruneCallReasons, type ScheduledCallDeps } from "./scheduledCalls.js";
import { prepareMorningCall } from "./morningCalls.js";
import { pruneDeliveries } from "./delivery/deliveries.js";
import type { TaskVoice } from "./providers/taskCalls.js";
import type { TaskCallContext } from "./taskCalls/context.js";
import { pruneDialLog } from "./taskCalls/service.js";
import { runDeletions, runTaskCallPasses } from "./taskCalls/worker.js";
import type { ErrandContext } from "./errands/context.js";
import { newErrandLoopState, runErrandPasses, stopErrandRuns } from "./errands/worker.js";
import type { StudioContext } from "./studio/context.js";
import { newStudioLoopState, runStudioPasses, stopStudioRuns } from "./studio/worker.js";
import type { WatchContext } from "./watches/context.js";
import { CHECK_EVERY_MS, pruneFileWatches, runFileWatchPass, type FileWatchContext } from "./fileWatches.js";
import { BATCH, newWatchLoopState, runWatchPasses } from "./watches/worker.js";
import { runCatalogPass, type CatalogContext } from "./deals/catalog.js";
import { PoliteFetcher } from "./deals/fetcher.js";
import { warsawDay } from "./deals/chains/common.js";
import { ADAPTERS, type DealsDeps } from "./deals/service.js";
import { checkDealWatches, tellDealWatches, tidyDealWatches, type DealWatchContext } from "./deals/dealWatches.js";
import type { ReadChain } from "./deals/types.js";
import { checkFareWatches, tidyFareWatches, type FareWatchContext } from "./fares/fareWatches.js";
import { pruneVoiceVerdicts } from "./voiceVerdicts.js";
import { pruneProactiveDecisions } from "./proactiveGate.js";
import { runDueBriefs } from "./dailyBrief.js";
import { reachOutQuietHours } from "./reachOut.js";

import { log } from "./log.js";

export { log };

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** Waits up to `ms`, checking `shouldStop` every second so shutdown isn't held up. */
async function pause(ms: number, shouldStop: () => boolean) {
  for (let waited = 0; waited < ms && !shouldStop(); waited += 1000) await sleep(Math.min(1000, ms - waited));
}

export interface WorkerDeps {
  push?: PushSender;
  sms?: SmsSender;
  cipher?: TextCipher;
  news: NewsDeps;
  taskCalls?: TaskCallContext;
  errands?: ErrandContext;
  studio?: StudioContext;
  watches?: WatchContext;
  /** File-ready pushes (9 Nov 2026); only with MEMORY_ENCRYPTION_KEY and DOCUMENTS_ORIGIN. */
  fileWatches?: FileWatchContext;
  /** On my radar alerts (decision 2026-11-10-radar-alerts); only with RADAR_ALERTS_ENABLED=1. */
  radar?: RadarContext;
  /** The leaflet catalog's scans (decision 2026-11-12-leaflet-catalog); only with DEALS_CATALOG_ENABLED=1. */
  catalog?: CatalogContext;
  /** Deal watches (decision 2026-11-13-leaflet-results-and-deal-watches): told and tidied in the catalog's loop. */
  dealWatches?: DealWatchContext;
  /** Fare watches (owner, 1 Dec 2026): Kiwi.com searched on each watch's schedule; only with FARE_WATCHES_ENABLED=1. */
  fareWatches?: FareWatchContext;
  /** Calling codes a text may go to, checked again when it is sent (ADR-704); how long call-back routes last. */
  limits?: Pick<AbuseLimits, "allowedCountryCodes"> & Partial<Pick<AbuseLimits, "callbackRouteDays">>;
  /** Deletes Doddy's records at Twilio, deleteAfterMinutes after they are final (ADR-753): the main account's... */
  deleter?: RecordDeleter;
  /** ...and the task-call account's, with that account's own credentials. */
  taskDeleter?: RecordDeleter;
  deleteAfterMinutes?: number;
  /** Places scheduled calls (ADR-754); only when calls are fully set up, else due calls fail with a notice. */
  scheduledCalls?: Omit<ScheduledCallDeps, "db" | "cipher" | "now">;
  /** Morning calls (decision 2026-11-14-morning-call): each due one becomes that day's scheduled call. Only with MORNING_CALLS_ENABLED=1. */
  morningCalls?: { enabled: boolean };
  /** Deletes phone-agent conversations queued at account deletion when task calls (and their worker) are off. */
  phoneAgentVoice?: TaskVoice;
  /** The phone agent whose conversations no call owns are swept (with phoneAgentVoice). */
  phoneAgentId?: string;
}

/**
 * Independent loops until `shouldStop()`: one sends queued updates every ~2 s (plus hourly tidying), one builds
 * due news digests, one deletes Doddy's records at Twilio, one places scheduled calls, and one each for call cases,
 * errands and price watches. They are separate so a slow feed or AI call can't hold back time-sensitive
 * pushes such as a PIN-lock alert. Logs counts and ids only, never message text or phone
 * numbers. Safe to run more than once at a time: every job is claimed with FOR UPDATE SKIP LOCKED.
 */
export async function runWorkerLoop(db: Db, deps: WorkerDeps, shouldStop: () => boolean): Promise<void> {
  const loops = [dispatchLoop(db, deps, shouldStop), digestLoop(db, deps.news, shouldStop), deletionLoop(db, deps, shouldStop),
    callLoop(db, deps, shouldStop), briefLoop(db, deps, shouldStop)];
  if (deps.taskCalls) loops.push(taskCallLoop(deps.taskCalls, shouldStop));
  else if (deps.phoneAgentVoice) loops.push(conversationDeletionLoop(db, deps.phoneAgentVoice, shouldStop));
  if (deps.phoneAgentVoice && deps.phoneAgentId) loops.push(phoneAgentSweepLoop(db, deps.phoneAgentVoice, deps.phoneAgentId, shouldStop));
  if (deps.errands) loops.push(errandLoop(deps.errands, shouldStop));
  if (deps.studio) loops.push(studioLoop(deps.studio, shouldStop));
  if (deps.watches) loops.push(watchLoop(deps.watches, shouldStop));
  if (deps.fileWatches) loops.push(fileWatchLoop(deps.fileWatches, shouldStop));
  if (deps.radar) loops.push(radarLoop(deps.radar, shouldStop));
  if (deps.catalog) loops.push(catalogLoop(deps.catalog, deps.dealWatches, shouldStop));
  if (deps.fareWatches) loops.push(fareWatchLoop(deps.fareWatches, shouldStop));
  await Promise.all(loops);
}

/**
 * The leaflet catalog (decision 2026-11-12-leaflet-catalog): every few minutes, scans the chains whose last scan is
 * older than DEALS_CATALOG_EVERY_HOURS, one at a time; a scan reads only pages it hasn't read before. Its own loop, so
 * minutes of page reads never hold back pushes. Logs codes and counts only.
 */
async function catalogLoop(ctx: CatalogContext, dealWatches: DealWatchContext | undefined, shouldStop: () => boolean) {
  while (!shouldStop()) {
    try {
      const counts = await runCatalogPass(ctx, shouldStop);
      if (Object.keys(counts).length) log("leaflet catalog passes", counts);
    } catch (err) {
      log("leaflet catalog pass failed", { error: (err as Error).message });
    }
    // Deal watches (decision 2026-11-13-leaflet-results-and-deal-watches): offers held by quiet hours are told when they
    // end, ended watches are deleted. The checks themselves run after a pass that scanned a chain (afterScans).
    if (dealWatches) {
      try {
        const told = await tellDealWatches(dealWatches);
        const tidied = await tidyDealWatches(dealWatches);
        if (Object.keys(told).length || Object.keys(tidied).length) log("deal watch passes", { ...told, ...tidied });
      } catch (err) {
        log("deal watch pass failed", { error: err instanceof Error ? err.name : "unknown" });
      }
    }
    await pause(5 * 60_000, shouldStop);
  }
}

/**
 * Fare watches (owner, 1 Dec 2026): every few minutes, checks the watches that are due (each every
 * FARE_WATCHES_CHECK_HOURS), tells about deals that wait (quiet hours hold them), and deletes ended watches. Its own loop,
 * so a slow Kiwi.com answer never holds back pushes. Logs counts only.
 */
async function fareWatchLoop(ctx: FareWatchContext, shouldStop: () => boolean) {
  while (!shouldStop()) {
    try {
      const counts = { ...(await checkFareWatches(ctx, shouldStop)), ...(await tidyFareWatches(ctx)) };
      if (Object.keys(counts).length) log("fare watch passes", counts);
    } catch (err) {
      log("fare watch pass failed", { error: err instanceof Error ? err.name : "unknown" });
    }
    await pause(5 * 60_000, shouldStop);
  }
}

/** The catalog worker's context, or undefined while leaflets or the catalog are off. With deal watches, each pass that
 * scanned a chain checks them against what it kept. */
export function catalogContext(db: Db, deals: DealsDeps | undefined, dealWatches?: DealWatchContext): CatalogContext | undefined {
  const c = deals?.settings.catalog;
  if (!deals || !deals.settings.enabled || !c?.enabled) return undefined;
  return {
    db, adapters: ADAPTERS, fetcher: deals.fetcher ?? new PoliteFetcher(), model: deals.scanModel, everyHours: c.everyHours,
    maxPagesPerChain: c.maxPagesPerChain, dailyTokensPerChain: c.dailyTokensPerChain, dailyTokens: c.dailyTokens,
    now: () => new Date(), today: () => warsawDay(new Date()), log,
    ...(dealWatches?.enabled ? { afterScans: (chains: ReadChain[]) => checkDealWatches(dealWatches, chains) } : {}),
  };
}

/**
 * On my radar alerts (decision 2026-11-10-radar-alerts): reads the feeds of the alerts that are due (each about
 * every 20 minutes, daily ones every 2 hours and at their summary time), records new matching stories and queues
 * their pushes. Its own loop, so slow feeds never hold back other pushes. Logs counts only.
 */
async function radarLoop(ctx: RadarContext, shouldStop: () => boolean) {
  while (!shouldStop()) {
    let more = false;
    try {
      const counts = await runRadarPass(ctx);
      if (Object.keys(counts).length) log("radar passes", counts);
      more = (counts.claimed ?? 0) >= 10;
    } catch (err) {
      log("radar passes failed", { error: (err as Error).message });
    }
    if (!more) await pause(30_000, shouldStop);
  }
}

/** The radar worker's context, or undefined while RADAR_ALERTS_ENABLED is off. */
export function radarContext(
  db: Db, enabled: boolean, news: NewsDeps, push: PushSender | undefined, cipher: TextCipher | undefined, quietHours?: QuietHours,
): RadarContext | undefined {
  if (!enabled) return undefined;
  return { db, news, push, cipher, quietHours, now: () => new Date(), log };
}

/**
 * Studio (ADR-740): starts queued jobs (up to 2 at once in this process), reaps interrupted ones,
 * deletes expired drafts and keeps deleting copies left at Anthropic. On shutdown, running jobs stop
 * and are stored as `interrupted`.
 */
async function studioLoop(ctx: StudioContext, shouldStop: () => boolean) {
  const state = newStudioLoopState();
  while (!shouldStop()) {
    try {
      const counts = await runStudioPasses(ctx, state);
      if (Object.keys(counts).length) log("studio passes", counts);
    } catch (err) {
      log("studio passes failed", { error: (err as Error).message });
    }
    await pause(2000, shouldStop);
  }
  await stopStudioRuns(state);
}

/**
 * Price watches (shopping stage 2): checks the watches that are due, one at a time and politely, and tidies
 * drafts and finished watches. Its own loop, so a slow shop never holds back pushes. A watch is checked about
 * every 6 hours, so the loop looks every 10 seconds (one cheap index lookup) and goes straight on while a full
 * batch was due. On shutdown the check in flight is given back unrecorded.
 */
async function watchLoop(ctx: WatchContext, shouldStop: () => boolean) {
  const state = newWatchLoopState();
  const stopWatcher = setInterval(() => { if (shouldStop()) state.shutdown.abort(); }, 500);
  try {
    while (!shouldStop()) {
      let more = false;
      try {
        const counts = await runWatchPasses(ctx, state);
        if (Object.keys(counts).length) log("watch passes", counts);
        more = (counts.claimed ?? 0) >= BATCH;
      } catch (err) {
        log("watch passes failed", { error: (err as Error).message });
      }
      if (!more) await pause(10_000, shouldStop);
    }
  } finally {
    clearInterval(stopWatcher);
  }
}

/**
 * File-ready pushes (9 Nov 2026): asks Doddy's backend whether the files being made are ready and queues one push for
 * each that is. Its own loop, so a slow backend never holds back other pushes.
 */
async function fileWatchLoop(ctx: FileWatchContext, shouldStop: () => boolean) {
  while (!shouldStop()) {
    try {
      const counts = await runFileWatchPass(ctx);
      if (Object.keys(counts).length) log("file watch passes", counts);
    } catch (err) {
      log("file watch passes failed", { error: (err as Error).message });
    }
    await pause(Math.min(CHECK_EVERY_MS, 5000), shouldStop);
  }
}

/**
 * Errands (ADR-570): starts queued research runs (up to 3 at once in this process, each up to the
 * time limit) and tidies expired drafts and unacknowledged results. Its own loop, so a long run never
 * holds back pushes. On shutdown, running errands stop and are stored as `interrupted`.
 */
async function errandLoop(ctx: ErrandContext, shouldStop: () => boolean) {
  const state = newErrandLoopState();
  while (!shouldStop()) {
    try {
      const counts = await runErrandPasses(ctx, state);
      if (Object.keys(counts).length) log("errand passes", counts);
    } catch (err) {
      log("errand passes failed", { error: (err as Error).message });
    }
    await pause(2000, shouldStop);
  }
  await stopErrandRuns(state);
}

/**
 * Call cases (ADR-500): scheduled dials, the goodbye at the time limit, the kill switch, answer
 * cards, costs and deletions. Its own loop, so a slow provider call never holds back pushes.
 */
/** Without task calls, only the ElevenLabs deletions queued at account deletion still need a worker. */
async function conversationDeletionLoop(db: Db, voice: TaskVoice, shouldStop: () => boolean) {
  while (!shouldStop()) {
    try {
      const n = await runDeletions({ db, voice, now: () => new Date(), log });
      if (n) log("conversation deletions", { processed: n });
      if (n) continue;
    } catch (err) {
      log("conversation deletions failed", { error: (err as Error).message });
    }
    await pause(30_000, shouldStop);
  }
}

/**
 * Every 3 hours (and at start), the phone agent's conversations no call owns are queued for deletion; the task-call
 * loop or, with task calls off, the loop above deletes them. Like the task agents' sweep (`sweepOrphans`).
 */
async function phoneAgentSweepLoop(db: Db, voice: TaskVoice, agentId: string, shouldStop: () => boolean) {
  while (!shouldStop()) {
    try {
      await sweepPhoneAgentOrphans({ db, voice, now: () => new Date(), log }, agentId);
    } catch (err) {
      log("phone agent sweep failed", { error: (err as Error).message });
    }
    await pause(3 * 3600_000, shouldStop);
  }
}

/** The daily brief (src/dailyBrief.ts): once a minute, the briefs that are due. Logs counts only. */
async function briefLoop(db: Db, deps: { push?: PushSender; cipher?: TextCipher }, shouldStop: () => boolean) {
  while (!shouldStop()) {
    try {
      const counts = await runDueBriefs({ db, push: deps.push, cipher: deps.cipher, now: () => new Date(), quietHours: reachOutQuietHours(), log });
      if (counts.sent || counts.failed) log("daily brief pass", counts);
    } catch (err) {
      log("daily brief pass failed", { error: (err as Error).message });
    }
    await pause(60_000, shouldStop);
  }
}

async function taskCallLoop(ctx: TaskCallContext, shouldStop: () => boolean) {
  const state = { lastSweep: 0 };
  while (!shouldStop()) {
    try {
      const counts = await runTaskCallPasses(ctx, state);
      if (Object.keys(counts).length) log("task-call passes", counts);
    } catch (err) {
      log("task-call passes failed", { error: (err as Error).message });
    }
    await pause(2000, shouldStop);
  }
}

async function dispatchLoop(
  db: Db, deps: { push?: PushSender; sms?: SmsSender; cipher?: TextCipher; limits?: WorkerDeps["limits"] },
  shouldStop: () => boolean,
) {
  let lastTidy = 0;
  while (!shouldStop()) {
    try {
      const r = await dispatchDue(db, { push: deps.push, sms: deps.sms, cipher: deps.cipher, allowedCountryCodes: deps.limits?.allowedCountryCodes });
      // Texts whose outcome is unknown are looked up at Twilio a little later (DOD-09).
      await reconcileUnknownSms(db, deps.sms);
      if (Date.now() - lastTidy > 3_600_000) {
        lastTidy = Date.now();
        // Expired sessions are already refused by findSession; this only reclaims space.
        const sessions = await purgeExpiredSessions(db);
        await pruneCounters(db); // daily counts older than two days (ADR-702)
        const pruned = await pruneNewsCache(db);
        const deletions = await pruneDeletions(db);
        const reasons = await pruneCallReasons(db);
        const deliveries = await pruneDeliveries(db); // lapsed quotes and finished deliveries' details
        const dialLog = await pruneDialLog(db); // task calls' dial log past what the limits read
        // Call-back routes past CALLBACK_ROUTE_DAYS (never used after that either).
        const routes = await pruneCallbackRoutes(db, deps.limits?.callbackRouteDays ?? DEFAULT_ABUSE_LIMITS.callbackRouteDays);
        // Sent-story dedupe rows and old digests, old radar stories and finished file watches: here rather than in their
        // own loops (every 5 to 30 seconds), which read these tables far more often than anything expires.
        const news = await pruneNews(db);
        const radarHits = await pruneRadarHits(db);
        const fileWatches = await pruneFileWatches(db);
        const voiceVerdicts = await pruneVoiceVerdicts(db); // the main agent's scoring verdicts past 30 days
        const proactiveDecisions = await pruneProactiveDecisions(db); // the gate's decisions past 30 days (codes only)
        if (sessions || pruned || deletions || reasons || deliveries || dialLog || routes || news || radarHits || fileWatches || voiceVerdicts || proactiveDecisions) {
          log("tidied", {
            sessions, newsCacheRows: pruned, deletionRows: deletions, callReasons: reasons, deliveryRows: deliveries, dialLogRows: dialLog,
            callbackRoutes: routes, newsRows: news, radarHits, fileWatches, voiceVerdicts, proactiveDecisions,
          });
        }
      }
      if (r.processed || r.reaped) log("dispatch pass", r);
      if (r.processed) continue; // more may be due
    } catch (err) {
      log("dispatch pass failed", { error: (err as Error).message });
    }
    await sleep(2000);
  }
}

/** Once a minute, the due deletions of Doddy's records at Twilio, each on its own account. */
async function deletionLoop(db: Db, deps: WorkerDeps, shouldStop: () => boolean) {
  const after = deps.deleteAfterMinutes ?? deleteAfterMinutes(DELETE_AFTER_HOURS_DEFAULT);
  while (!shouldStop()) {
    try {
      await runDueDeletions(db, { main: deps.deleter, task: deps.taskDeleter }, after);
    } catch (err) {
      log("twilio deletion pass failed", { error: (err as Error).message });
    }
    await pause(60_000, shouldStop);
  }
}

/**
 * Scheduled calls, one at a time, checked every few seconds so a call rings close to its time. A due morning call is
 * first made that day's scheduled call, so the same pass checks and places it.
 */
async function callLoop(db: Db, deps: WorkerDeps, shouldStop: () => boolean) {
  while (!shouldStop()) {
    const handled = await runCallPass(db, deps);
    if (!handled) await pause(5000, shouldStop);
  }
}

/** One pass of the call loop: a due morning call (only with the switch on) becomes that day's call, then one due call is placed. */
export async function runCallPass(
  db: Db, deps: Pick<WorkerDeps, "cipher" | "scheduledCalls" | "morningCalls">, now?: () => Date,
): Promise<boolean> {
  let handled = false;
  try {
    if (deps.morningCalls?.enabled) handled = await prepareMorningCall({ db, cipher: deps.cipher, ...(now ? { now } : {}) });
  } catch (err) {
    log("morning call pass failed", { error: (err as Error).message });
  }
  try {
    handled = (await placeDueCall({ db, cipher: deps.cipher, ...deps.scheduledCalls, ...(now ? { now } : {}) })) || handled;
  } catch (err) {
    log("scheduled call pass failed", { error: (err as Error).message });
  }
  return handled;
}

/** Digests that are due, a batch at a time; after a full batch the next one starts at once, else in 10 seconds. */
async function digestLoop(db: Db, news: NewsDeps, shouldStop: () => boolean) {
  while (!shouldStop()) {
    try {
      // runDueDigests logs what it built; a full batch means more may be due now, and a digest more than two hours
      // late is skipped, so the next batch should not wait.
      if (await runDueDigests(db, news) >= DIGEST_BATCH) continue;
    } catch (err) {
      log("news digest pass failed", { error: (err as Error).message });
    }
    await pause(10_000, shouldStop);
  }
}
