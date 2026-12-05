import { createServer, type Server } from "node:http";
import { AccountEraser } from "./account.js";
import { type AssistReply, AssistService } from "./assist.js";
import { ASK_DEDUP, RequestOnce } from "./idempotency.js";
import { AccountLinker, LinkedAccountVerifier } from "./accountLinks.js";
import { AccountSessionIssuer } from "./accountSession.js";
import { AccountSessionOrSupabaseVerifier, AnyOfSessionVerifier, DevSessionVerifier, type FetchJson, RevocableSessionVerifier, type SessionVerifier, SignedSessionVerifier, SupabaseSessionVerifier, TokenFloors } from "./auth.js";
import { defaultRegistry } from "./capabilities.js";
import type { Config } from "./config.js";
import { DAY_MS, DEVICE_KEPT_DAYS, DeviceRegistry } from "./devices.js";
import { DeviceSessionIssuer } from "./deviceSession.js";
import { DOCUMENT_STALE_AFTER_MS, DocumentLinks, DocumentSeal } from "./documents.js";
import { AnthropicClaudeProvider, type ClaudeProvider, MockClaudeProvider } from "./tools/claude.js";
import { createHandler } from "./http.js";
import { runHousekeeping } from "./housekeeping.js";
import { MemoryChat } from "./memory/chat.js";
import { MemoryCipher } from "./memory/crypto.js";
import { MEMORY_KEPT_DAYS } from "./memory/contract.js";
import { MemoryService } from "./memory/service.js";
import { ThreadService } from "./messages/service.js";
import { CoinbaseCdpWallet } from "./payments/coinbase.js";
import { MockPaymentSeller } from "./payments/mockSeller.js";
import { PublicHttps, type SellerHttp } from "./payments/net.js";
import { PaymentsService } from "./payments/service.js";
import { MockPaymentWallet, type PaymentWallet } from "./payments/wallet.js";
import { ComposioCalendarProvider } from "./providers/composio.js";
import { MockCalendarProvider } from "./providers/mock.js";
import { UnconfiguredCalendarProvider, UnconfiguredToolsProvider } from "./providers/unconfigured.js";
import type { CalendarProvider } from "./providers/types.js";
import { ConnectedAppsService, PROVIDER as CALENDAR_PROVIDER } from "./service.js";
import { ANTHROPIC_FILE_CLEANUP, Store, SUPABASE_AUTH_CLEANUP } from "./store.js";
import { UsageLimiter } from "./policy.js";
import { ShopifyUcpService } from "./shopify/ucp.js";
import { HttpAllegroClient } from "./products/allegro.js";
import type { LedgerEvent } from "./usageLedger.js";
import { TOOLKITS } from "./tools/catalog.js";
import { ComposioToolsProvider } from "./tools/composio.js";
import { MockToolsProvider } from "./tools/mock.js";
import type { ToolsProvider } from "./tools/provider.js";
import { CloudToolsService } from "./tools/service.js";
import { MockWebSearchProvider, MonidWebSearchProvider, type WebSearchProvider } from "./tools/websearch.js";
import { type DuffelClient, HttpDuffelClient } from "./flights/duffel.js";
import { HttpKiwiClient, type KiwiClient } from "./flights/kiwi.js";
import { AccountContext } from "./web/chatContext.js";
import { WebRoutes } from "./web/routes.js";
import { oldestKeptDay } from "./web/logbook.js";
import { REDEEM_LIMITS, SESSION_IDLE_MS, WebAuth } from "./web/sessions.js";
import { SocialSignIn, SupabaseUserRemover } from "./web/social.js";
import { OWNER_AUDIT_KEPT_DAYS, OwnerPanel, SupabaseUserDirectory } from "./web/owner.js";
import { WebStatic } from "./web/static.js";

/** Composition root: picks adapters strictly from validated config (mock never silently replaces live). */
export async function buildApp(
  config: Config,
  overrides: {
    provider?: CalendarProvider;
    toolsProvider?: ToolsProvider;
    webSearch?: WebSearchProvider | null;
    /** Flights (decision 2026-11-11-flights-kiwi-search-duffel-booking); tests pass fakes. */
    flights?: { kiwi: KiwiClient | null; duffel: DuffelClient | null; bookingEnabled: boolean } | null;
    claude?: ClaudeProvider | null;
    /** The model that chats with a person's kept notes and conversations (ADR-603). */
    chatClaude?: ClaudeProvider | null;
    store?: Store;
    verifier?: SessionVerifier;
    /** Where the Supabase project's signing keys are fetched (tests answer it themselves). */
    supabaseFetchJson?: FetchJson;
    paymentWallet?: PaymentWallet | null;
    sellerHttp?: SellerHttp;
    shopify?: ShopifyUcpService | null;
    /** find_products' shop APIs; tests pass fakes. */
    products?: { allegro: import("./products/allegro.js").AllegroClient | null; shopify: import("./products/service.js").ShopCatalogSearch | null } | null;
  } = {},
) {
  const store =
    overrides.store ?? (await Store.open({ url: config.databaseUrl ?? undefined, caCert: config.databaseCaCert ?? undefined, dataDir: config.dbPath }));
  let provider: CalendarProvider;
  if (overrides.provider) provider = overrides.provider;
  else if (config.mode === "live") {
    // Live without Composio (web search only): the calendar says "not set up", never demo data.
    provider = config.composio ? new ComposioCalendarProvider(config.composio) : new UnconfiguredCalendarProvider();
  } else provider = new MockCalendarProvider();

  // A person's cut-off second (ADR-709): deleting the account ends every token issued before it, for
  // any verifier this server builds. A verifier handed in by a test is used as it is.
  const floors = new TokenFloors(store);
  // The iPhones that signed in with their device id (decision 2026-11-12-account-and-device-tokens, c): stored, listed and
  // revoked, and a join to another account that expires. A revoke or an ended join refuses that iPhone's tokens like the
  // cut-off above does, so every verifier this server builds for device tokens takes it.
  const joinMs = config.deviceJoinDays * DAY_MS;
  const devices = new DeviceRegistry(store, { joinMs, log: (line) => process.stdout.write(`${JSON.stringify(line)}\n`) });
  // Decision 2026-11-08-required-account: one Supabase verifier (one key cache) for every sign-in check,
  // and a Doddy account that took over an iPhone's earlier data works on that data.
  const supabase = config.authMode === "supabase" && config.supabaseUrl
    ? new SupabaseSessionVerifier({ projectUrl: config.supabaseUrl, ...(overrides.supabaseFetchJson ? { fetchJson: overrides.supabaseFetchJson } : {}) })
    : null;
  const verifier: SessionVerifier =
    overrides.verifier ?? new RevocableSessionVerifier(new LinkedAccountVerifier(sessionVerifier(config, supabase), store, floors), floors, devices);
  const accountLinker = new AccountLinker({
    store,
    accounts: supabase,
    // The iPhone's own device session (valid and not cut off, ADR-709) starts a link and can undo it.
    devices: config.accountKeys ? new RevocableSessionVerifier(new SignedSessionVerifier(config.accountKeys), floors, devices) : null,
    floors,
    log: (line) => process.stdout.write(`${JSON.stringify(line)}\n`),
  });

  const service = new ConnectedAppsService({
    store,
    provider,
    registry: defaultRegistry(),
    limits: config.limits,
    publicBaseUrl: config.publicBaseUrl,
    appReturnUrl: config.appReturnUrl,
    completionMode: provider.mode === "mock" ? "mock" : (config.composio?.completionMode ?? "verifier"),
    log: (line) => process.stdout.write(`${JSON.stringify(line)}\n`),
  });
  // Online accounts. Live: only toolkits with their own settings are connectable; the rest say so.
  let toolsProvider: ToolsProvider;
  if (overrides.toolsProvider) toolsProvider = overrides.toolsProvider;
  else if (config.mode === "live") {
    toolsProvider = config.composio ? new ComposioToolsProvider(config.composio.apiKey, config.toolkits) : new UnconfiguredToolsProvider();
  }
  else toolsProvider = new MockToolsProvider();
  // Web search: live only with a Monid key (otherwise "not set up"); mock mode uses offline demo results.
  const webSearch =
    overrides.webSearch !== undefined
      ? overrides.webSearch
      : config.mode === "live"
        ? config.monid
          ? new MonidWebSearchProvider(config.monid, fetch, 1_000, { log: (line) => process.stdout.write(`${JSON.stringify(line)}\n`) })
          : null
        : new MockWebSearchProvider();
  // Every live Anthropic call writes a content-free usage row for its account (usageLedger.ts); mock calls cost nothing and write none.
  const usageDeps = { recorder: { record: (event: LedgerEvent) => store.recordClaudeCall(event) }, log: (line: Record<string, unknown>) => process.stdout.write(`${JSON.stringify(line)}\n`) };
  // Claude (ADR-564): live only with an Anthropic key; mock mode uses offline demo text.
  const claude =
    overrides.claude !== undefined ? overrides.claude : config.mode === "live" ? (config.claude ? new AnthropicClaudeProvider(config.claude, undefined, undefined, usageDeps) : null) : new MockClaudeProvider();
  // Document links are signed with their own key, derived from the session key (signingKeys.ts); without one, make_document says "not set up".
  const documentLinks = config.accountKeys ? new DocumentLinks(config.accountKeys, config.publicBaseUrl) : null;
  // Files are kept only encrypted, with the memory key (decision 2026-11-12-documents-at-rest); without it, "not set up" too.
  store.sealDocumentsWith(config.memoryKey ? new DocumentSeal(new MemoryCipher(config.memoryKey)) : null);
  // Booking emails are read by the small chat model (DODDY_CHAT_MODEL) when the server has one.
  const travelClaude =
    overrides.chatClaude !== undefined ? overrides.chatClaude : config.mode === "live" ? (config.chatClaude ? new AnthropicClaudeProvider(config.chatClaude) : claude) : claude;
  // Flights: live only, each part only when the owner set it (decision 2026-11-11-flights-kiwi-search-duffel-booking).
  const flights =
    overrides.flights !== undefined
      ? overrides.flights
      : config.mode === "live"
        ? {
            kiwi: config.flights.kiwiUrl ? new HttpKiwiClient(config.flights.kiwiUrl) : null,
            duffel: config.flights.duffelToken ? new HttpDuffelClient(config.flights.duffelToken, config.flights.duffelBaseUrl) : null,
            bookingEnabled: config.flights.bookingEnabled,
          }
        : null;
  // find_products (decision 2026-11-29-doddy-does-more-on-his-own): Allegro when the owner set its keys, Shopify's catalog in live mode.
  const shopify = config.mode === "live" ? (overrides.shopify === undefined ? new ShopifyUcpService() : overrides.shopify) : null;
  const products =
    overrides.products !== undefined
      ? overrides.products
      : config.mode === "live"
        ? { allegro: config.allegro ? new HttpAllegroClient(config.allegro.clientId, config.allegro.clientSecret, config.allegro.environment) : null, shopify }
        : null;
  const tools = new CloudToolsService({
    store,
    provider: toolsProvider,
    flights,
    products,
    claude,
    travelClaude,
    documentLinks,
    webSearch,
    limits: config.limits,
    publicBaseUrl: config.publicBaseUrl,
    appReturnUrl: config.appReturnUrl,
    completionMode: toolsProvider.mode === "mock" ? "mock" : (config.composio?.completionMode ?? "verifier"),
    log: (line) => process.stdout.write(`${JSON.stringify(line)}\n`),
  });
  // Beta device sign-in (ADR-563): first-device, open (ADR-587: other iPhones get Ask Doddy only) or
  // invite codes, and a signing key (config checks both). Whether the first caller may claim a server
  // with no owner yet (ADR-707) and the invite limits (ADR-709) come from config.
  const deviceSessions =
    (config.deviceSignup !== "off" || config.deviceInviteCodes.length > 0) && config.signingKeys && config.identifierKey
      ? new DeviceSessionIssuer(config.signingKeys, {
          signup: config.deviceSignup,
          inviteCodes: config.deviceInviteCodes,
          store,
          identifierKey: config.identifierKey,
          ownerClaim: config.ownerClaim,
          inviteLimits: config.inviteLimits,
          devices,
          joinMs,
          log: (line) => process.stdout.write(`${JSON.stringify(line)}\n`),
        })
      : null;
  // The Doddy account's Supabase token exchanged once for this server's own session on an iPhone (decision
  // 2026-11-12-one-token-per-server): where the server checks Supabase tokens and has a session key to sign with. The session
  // is checked by the verifier above, next to the Supabase token, which this does not stop accepting anywhere.
  const accountSessions =
    supabase && config.accountKeys && config.identifierKey
      ? new AccountSessionIssuer({
          accounts: supabase,
          keys: config.accountKeys,
          identifierKey: config.identifierKey,
          store,
          floors,
          devices,
          log: (line) => process.stdout.write(`${JSON.stringify(line)}\n`),
        })
      : null;
  // Doddy Web (ADR-600): only when DODDY_WEB_ORIGIN is set.
  const webAuth = config.web
    ? new WebAuth(store, config.web.origin, config.web.trustProxy, { ...REDEEM_LIMITS, perClientPerQuarter: config.web.signInTriesPerClient })
    : null;
  // Notes and conversations kept on request, and chat over them (ADR-603). Without DODDY_MEMORY_KEY the
  // routes answer "not set up"; chat uses its own (smaller) model, live only with an Anthropic key.
  const log = (line: Record<string, unknown>) => process.stdout.write(`${JSON.stringify(line)}\n`);
  const memory = new MemoryService({ store, cipher: config.memoryKey ? new MemoryCipher(config.memoryKey) : null, log });
  const chatClaude =
    overrides.chatClaude !== undefined ? overrides.chatClaude : config.mode === "live" ? (config.chatClaude ? new AnthropicClaudeProvider(config.chatClaude, undefined, undefined, usageDeps) : null) : claude;
  // The chat also reads the account's other parts (ADR-604): Logbook, apps, documents, receipts.
  const account = new AccountContext({ store, memory, tools });
  const memoryChat = new MemoryChat({ memory, store, claude: chatClaude, limits: config.limits, account, log });
  // The Messages copy for the web, with the same key; without it the routes answer "not set up".
  const thread = new ThreadService({ store, cipher: config.memoryKey ? new MemoryCipher(config.memoryKey) : null, log });
  // Deleting the account (ADR-674): each connection is removed by the provider that made it, and
  // each linked Google or Apple sign-in at Supabase, with the secret key (ADR-818).
  const supabaseUsers = config.web?.social?.secretKey ? new SupabaseUserRemover(config.web.social.projectUrl, config.web.social.secretKey) : null;
  // Finished Ask Doddy answers kept a few minutes in memory so a repeated request id is not paid for twice; account deletion drops them.
  const askOnce = new RequestOnce<AssistReply>(ASK_DEDUP);
  const accountEraser = new AccountEraser({
    forget: (userId) => void askOnce.forgetUser(userId),
    store,
    removers: [
      { providers: [CALENDAR_PROVIDER], remove: (connectionId, signal) => provider.removeConnection({ connectionId, signal }) },
      { providers: Object.keys(TOOLKITS), remove: (connectionId, signal) => toolsProvider.removeConnection({ connectionId, signal }) },
      ...(supabaseUsers ? [supabaseUsers] : []),
      // A document's copy at Anthropic still owed a deletion when the account is erased: removed now, or kept queued.
      ...(claude ? [{ providers: [ANTHROPIC_FILE_CLEANUP], remove: (id: string, signal: AbortSignal) => claude.deleteFile(id, signal) }] : []),
    ],
    timeoutMs: config.limits.providerTimeoutMs,
    floors,
    log,
  });
  // Payments. Live: a wallet exists only when the owner chose and configured one (default: none, so
  // every payment route says "not set up"). Mock mode uses the demo wallet and the offline demo seller.
  const paymentWallet: PaymentWallet | null =
    overrides.paymentWallet !== undefined
      ? overrides.paymentWallet
      : config.mode === "mock"
        ? new MockPaymentWallet()
        : config.payments.wallet === "coinbase_cdp" && config.payments.cdp
          ? new CoinbaseCdpWallet(config.payments.cdp)
          : null;
  const payments = new PaymentsService({
    store,
    mode: config.mode,
    wallet: paymentWallet,
    http: overrides.sellerHttp ?? (config.mode === "mock" ? new MockPaymentSeller(config.payments.network) : new PublicHttps()),
    policy: {
      network: config.payments.network,
      maxPerPayment: config.payments.maxPerPayment,
      confirmAmount: config.payments.confirmAmount,
      userDaily: config.payments.userDaily,
      serviceDaily: config.payments.serviceDaily,
      allowedHosts: config.payments.allowedHosts,
      queryHosts: config.payments.queryHosts,
    },
    limits: config.limits,
  });
  // Apple and Google on the web (ADR-818): only with the Supabase project's URL and publishable key.
  const social =
    config.web?.social && webAuth
      ? new SocialSignIn(store, webAuth, config.web.social, { appScheme: appScheme(config.appReturnUrl), trustProxy: config.web.trustProxy, joinMs, log })
      : null;
  // The owner panel (decision 2026-11-09-usage-counts-on-by-default): only with DODDY_OWNER_ACCOUNTS set. The
  // accounts' emails and sign-in dates come from Supabase's admin API, with the secret key, when it is set.
  const ownerDirectory =
    config.supabaseProjectUrl && config.supabaseSecretKey ? new SupabaseUserDirectory(config.supabaseProjectUrl, config.supabaseSecretKey) : null;
  const ownerPanel = config.ownerAccounts.length > 0 ? new OwnerPanel(store, config.ownerAccounts, ownerDirectory, config.limits.providerTimeoutMs) : null;
  const web =
    config.web && webAuth
      ? {
          auth: webAuth,
          routes: new WebRoutes(webAuth, store, verifier, config.limits.maxBodyBytes, { service: memory, chat: memoryChat }, thread, social, accountEraser, deviceSessions, ownerPanel, devices),
          pages: new WebStatic(config.web.distDir, config.web.origin),
        }
      : null;
  // Real Shopify/Shop MCP only. Offline/mock mode never invents products or carts.
  // Anonymous Shop MCP calls create carts and checkouts but cannot charge or place orders.
  // Ask Doddy (ADR-587): always routed; without an Anthropic key it says "not set up" (503).
  const assist = new AssistService({ store, once: askOnce, claude, limits: config.limits, log: (line) => process.stdout.write(`${JSON.stringify(line)}\n`) });
  const handler = createHandler({
    service,
    tools,
    payments,
    shopify,
    ...(shopify ? { shopifyLimiter: new UsageLimiter(store, config.limits) } : {}),
    verifier,
    deviceSessions,
    accountSessions,
    web,
    assist,
    account: accountEraser,
    accountLinker,
    documents: documentLinks ? { links: documentLinks, store } : null,
    // Health asks the database and answers with its status only; the running commit is in the start log.
    health: { ping: () => store.ping() },
    appReturnUrl: config.appReturnUrl,
    maxBodyBytes: config.limits.maxBodyBytes,
    trustProxy: config.trustProxy,
  });
  // Last line of defence: a handler failure closes that one connection, never the process.
  const server: Server = createServer((req, res) => {
    handler(req, res).catch(() => res.destroy());
  });
  server.requestTimeout = 20_000;
  server.headersTimeout = 10_000;
  // Retention and abandoned sign-ins: once at start, then hourly while the server runs. The sweeps run first so an
  // expired attempt's connection is queued for removal before prune drops the attempt. Every step runs even when an
  // earlier one fails, and each failure is logged by the step's name (`housekeeping.ts`). Kept memory (ADR-603) is
  // swept here too. Documents written in plain text before they were encrypted at rest are encrypted last, once each
  // (idempotent; decision 2026-11-12-documents-at-rest). A run still going when the next is due is not doubled.
  let running = false;
  const housekeeping = () => {
    if (running) return;
    running = true;
    const now = Date.now();
    const kept = now - MEMORY_KEPT_DAYS * 86_400_000;
    void runHousekeeping(
      [
        ["sweep_calendar", () => service.sweepAbandoned()],
        ["sweep_tools", () => tools.sweepAbandoned()],
        // ADR-818: a deleted person's Supabase sign-in, when the first try failed.
        ...(supabaseUsers ? [["sweep_supabase", () => accountEraser.sweep([SUPABASE_AUTH_CLEANUP])] as const] : []),
        ["prune", () => store.prune(now)],
        ["documents_stale", () => store.failStaleDocuments(now, DOCUMENT_STALE_AFTER_MS)],
        ["documents", () => store.pruneDocuments(now)],
        ["claude_usage", () => store.pruneClaudeUsage(now - 400 * 86_400_000)],
        ["logbook", () => store.pruneLogbook(oldestKeptDay(now))],
        ["owner_audit", () => store.pruneOwnerAudit(now - OWNER_AUDIT_KEPT_DAYS * 86_400_000)],
        ["token_floors", () => store.pruneTokenFloors(now)],
        ["device_cutoffs", () => store.pruneDeviceCutoffs(now)],
        ["devices", () => store.pruneDevices(now - DEVICE_KEPT_DAYS * DAY_MS)],
        ["account_link_codes", () => store.pruneAccountLinkCodes(now)],
        ...(web ? [["web", () => store.pruneWeb(now, SESSION_IDLE_MS)] as const] : []),
        ["memory_conversations", () => store.pruneMemoryConversations(kept)],
        ["memory_notes", () => store.pruneMemoryNotes(kept)],
        ["messages", () => store.pruneMessageThreads(kept)],
        ["documents_encrypt", () => store.sealPlaintextDocuments()],
      ],
      log,
      () => store.closed, // the store closed with the server; the next start runs it again
    ).finally(() => {
      running = false;
    });
  };
  housekeeping();
  const pruning = setInterval(housekeeping, 3_600_000);
  pruning.unref();
  server.on("close", () => clearInterval(pruning));
  return { server, store, service, tools, payments, shopify, provider, assist };
}

/** Which sign-ins this server accepts (ADR-526). */
export function sessionVerifier(config: Config, prebuilt: SupabaseSessionVerifier | null = null): SessionVerifier {
  if (config.authMode === "dev") return new DevSessionVerifier();
  if (config.authMode === "signed") return new SignedSessionVerifier(config.signingKeys!);
  const supabase = prebuilt ?? new SupabaseSessionVerifier({ projectUrl: config.supabaseUrl! });
  // Development only (config enforces it): the owner's minted token still works next to Supabase.
  if (config.signingKeys) return new AnyOfSessionVerifier([new SignedSessionVerifier(config.signingKeys), supabase]);
  // Production rules: the account's Supabase token, and the backend's own session for it on an iPhone (an `acc` token). Nothing
  // else signed with the key is taken, and there are no owner tokens or device sessions to take (`signingKeys` is null).
  return config.accountKeys ? new AccountSessionOrSupabaseVerifier(new SignedSessionVerifier(config.accountKeys), supabase) : supabase;
}

/** The iPhone's own URL scheme, where its Apple or Google sign-in sheet ends (ADR-818): DODDY_APP_RETURN_URL's when it is a doddy scheme. */
export function appScheme(appReturnUrl: string): string {
  const scheme = new URL(appReturnUrl).protocol.slice(0, -1);
  return /^doddy(-[a-z]+)?$/.test(scheme) ? scheme : "doddy";
}
