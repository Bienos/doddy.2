import { buildApp } from "./app.js";
import { dealWatchContextFor } from "./deals/dealWatches.js";
import { JakdojadePartnerClient } from "./integrations/jakdojade.js";
import { loadConfig } from "./config.js";
import { createPool, migrateOrExit } from "./db.js";
import { fareWatchContext } from "./fares/fareWatches.js";
import { createAccountVerifier } from "./doddyAccount.js";
import { providersFrom, scheduledCallsFrom } from "./providers/index.js";
import { configureReachOut } from "./reachOut.js";
import { callsAvailable } from "./routes/twilioVoice.js";
import { taskCallContext } from "./taskCalls/context.js";
import { errandContext } from "./errands/context.js";
import { studioContext } from "./studio/context.js";
import { modelLabel } from "./studio/models.js";
import { watchContext } from "./watches/context.js";
import { fileWatchContext } from "./fileWatches.js";
import { catalogContext, log, radarContext, runWorkerLoop } from "./workerLoop.js";

const config = loadConfig();
const db = createPool(config.databaseUrl);
await migrateOrExit(db, log);
const providers = providersFrom(config);
// Unasked notifications per day and quiet hours for Doddy reaching the user on his own (src/reachOut.ts).
configureReachOut({ pushesPerDay: config.unaskedPushesPerDay, routinePushesPerDay: config.routinePushesPerDay, quietHours: config.quietHours });
const deps = {
  db, ...providers, twilioAuthToken: config.twilio?.authToken, publicBaseUrl: config.publicBaseUrl,
  accounts: config.supabaseUrl ? createAccountVerifier({ projectUrl: config.supabaseUrl }) : null,
  anonymousAccounts: config.anonymousAccounts, deviceTokens: config.deviceTokens,
  toolSecret: config.toolSecret, doddyPhoneNumber: config.doddyPhoneNumber,
  jakdojade: config.jakdojade ? new JakdojadePartnerClient(async () => config.jakdojade ?? null) : undefined,
  fileWatches: { origin: config.documentsOrigin }, radar: { enabled: config.radarAlertsEnabled },
  morningCalls: config.morningCalls,
  contactTexts: config.contactTextsEnabled,
  trustProxyHops: config.trustProxyHops, verifyDailyCap: config.verifyDailyCap, quietHours: config.quietHours,
};
const app = await buildApp(deps);
const calls = callsAvailable(deps);
app.log.info({
  // Without either, a new iPhone gets no account here (sign-in answers 503 not_configured, anonymous 403).
  doddyAccounts: !!config.supabaseUrl, anonymousAccounts: config.anonymousAccounts,
  // Whether device tokens of Doddy accounts run out, and after how many days (idle, absolute); never a token.
  deviceTokenExpiry: config.deviceTokens.enforce ? { idleDays: config.deviceTokens.idleDays, maxAgeDays: config.deviceTokens.maxAgeDays } : false,
  push: !!providers.push, sms: !!providers.sms, webhooks: !!config.publicBaseUrl,
  calls: calls.inbound, outboundCalls: calls.outbound,
  newsWriter: !!providers.news.writer, newsSearch: !!providers.news.search,
  newsSummary: !!providers.news.summary.summarizer, newsSummaryModel: config.newsSummarySettings.model,
  twilioDeleteAfterMinutes: providers.deleteAfterMinutes,
  taskCalls: !!(providers.taskCalls && providers.cipher && config.publicBaseUrl), taskCallsKillSwitch: config.taskCallSettings.killSwitch,
  errands: !!(providers.errands.researcher && providers.cipher), errandsModel: config.errandSettings.model,
  studio: !!(providers.studio.api && providers.cipher), studioModels: modelLabel(config.studioSettings.models),
  assistant: !!providers.assistant.responder, screenLook: !!providers.assistant.screen, assistantModel: config.assistantSettings.model,
  deals: config.dealsSettings.enabled, dealsReader: !!providers.deals.model, shoppingOffers: !!config.shoppingSettings.serperApiKey,
  dealsSearchShops: config.dealsSearchShops.length, affiliateRules: config.shoppingSettings.affiliateRules.length,
  watches: config.watchSettings.enabled && !!providers.cipher,
  contactTexts: config.contactTextsEnabled && !!providers.cipher && !!providers.sms,
  fileReadyPush: !!(config.documentsOrigin && providers.cipher && providers.push),
  radarAlerts: config.radarAlertsEnabled,
  morningCalls: config.morningCalls.enabled ? { maxPerServer: config.morningCalls.maxPerServer } : false,
  leafletCatalog: config.dealsSettings.enabled && !!config.dealsSettings.catalog?.enabled,
  dealWatches: config.dealWatchSettings.enabled && config.dealsSettings.enabled && !!config.dealsSettings.catalog?.enabled && !!providers.cipher,
  fareWatches: config.fareWatchSettings.enabled && !!providers.cipher,
  deliveries: config.uberDirect ? config.uberDirect.mode : false,
  ceidg: !!providers.ceidg,
  jakdojade: !!config.jakdojade,
}, "configured features");

// One service instead of web + worker (a small or free deploy): RUN_WORKER_IN_WEB=1 runs the
// worker loop in this process too. Jobs are claimed with SKIP LOCKED, so a separate worker
// running at the same time is still safe.
let stopping = false;
let workerDone: Promise<void> | undefined;
if (config.runWorkerInWeb) {
  log("worker started in the web process", { push: !!providers.push, sms: !!providers.sms });
  const taskCtx = taskCallContext(db, providers.taskCalls, providers.cipher, config.publicBaseUrl, providers.push, log);
  const errandCtx = errandContext(db, providers.errands, providers.cipher, providers.push, log);
  const studioCtx = studioContext(db, providers.studio, providers.cipher, providers.push, log);
  const watchCtx = watchContext(db, providers.watches, providers.cipher, providers.push, log);
  const fileWatchCtx = fileWatchContext(db, { origin: config.documentsOrigin }, providers.cipher, providers.push, log);
  const radarCtx = radarContext(db, config.radarAlertsEnabled, providers.news, providers.push, providers.cipher, config.quietHours);
  const dealWatchCtx = dealWatchContextFor({ db, ...providers, quietHours: config.quietHours }, log);
  const catalogCtx = catalogContext(db, providers.deals, dealWatchCtx);
  const fareWatchCtx = fareWatchContext(db, { settings: config.fareWatchSettings, cipher: providers.cipher, push: providers.push, quietHours: config.quietHours, log });
  workerDone = runWorkerLoop(db, {
    ...providers, taskCalls: taskCtx, errands: errandCtx, studio: studioCtx, watches: watchCtx, fileWatches: fileWatchCtx, radar: radarCtx,
    catalog: catalogCtx, dealWatches: dealWatchCtx, fareWatches: fareWatchCtx?.enabled ? fareWatchCtx : undefined,
    scheduledCalls: scheduledCallsFrom(config, providers), morningCalls: config.morningCalls,
  }, () => stopping);
}

const shutdown = async () => {
  stopping = true;
  await app.close();
  await workerDone;
  providers.push?.close();
  await db.end();
  process.exit(0);
};
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);

await app.listen({ host: "0.0.0.0", port: config.port });
