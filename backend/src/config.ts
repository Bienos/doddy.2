import { z } from "zod";
import type { InviteLimits } from "./deviceSession.js";
import { CdpKeyError, type CdpSettings, loadCdpKeys } from "./payments/coinbase.js";
import { NETWORK_IDS, NETWORKS, type NetworkId, parseUsdc } from "./payments/x402.js";
import { TOOLKIT_IDS, type ToolkitId } from "./tools/catalog.js";
import { DEFAULT_PLACES_PROVIDER, DEFAULT_WEB_SEARCH_PROVIDER, MONID_DEFAULT_BASE_URL, PLACES_PROVIDERS, type PlacesSource, WEB_SEARCH_PROVIDERS, type WebSearchSource } from "./tools/websearch.js";
import { DUFFEL_DEFAULT_URL } from "./flights/duffel.js";
import { KIWI_DEFAULT_URL } from "./flights/kiwi.js";
import { SigningKeys } from "./signingKeys.js";

/**
 * Environment configuration. Every value is read once at start-up and validated.
 * Live mode fails closed: a missing or malformed live prerequisite stops the server
 * instead of falling back to demo data. Error messages name variables, never values.
 */

export type Mode = "mock" | "live";
export type Env = "development" | "test" | "production";
export type AuthMode = "dev" | "signed" | "supabase";
export type CompletionMode = "verifier" | "callback";
/**
 * Whether an empty server (no owner row yet) can be claimed by the first iPhone that signs in
 * (ADR-707). `closed` means nobody can until the operator opens it.
 */
export type OwnerClaim = "open" | "closed";

export interface Limits {
  userDailyReads: number;
  /** Online-account tool runs (Gmail, Drive, Notion, Todoist, Outlook) per user per UTC day. */
  userDailyToolRuns: number;
  /** Web searches (Monid, paid by Doddy) per user, and for the whole service, per UTC day. */
  userDailyWebSearches: number;
  serviceDailyWebSearches: number;
  /** Claude runs (writing, summaries, documents; Doddy pays) per user, and for the service, per UTC day. */
  userDailyClaude: number;
  serviceDailyClaude: number;
  /**
   * One make_document counts as this many Claude runs against both daily caps (ADR-710): a single
   * document can take up to nine Anthropic calls, so counting it as one understated the cost.
   */
  documentClaudeUnits: number;
  /**
   * research_now runs (Claude searching the web and reading pages in the conversation; Doddy pays) per user per UTC
   * day: a count of its own, not the Claude runs above. Each also counts against `serviceDailyClaude`, the server's brake.
   */
  userDailyResearch: number;
  /** Documents being made in the background at the same moment: per user, and for the whole server (ADR-710). */
  userDocumentJobs: number;
  serviceDocumentJobs: number;
  /** Ask Doddy questions (typed, ADR-587; Doddy pays Anthropic) per user, and for the service, per UTC day. */
  userDailyAsk: number;
  serviceDailyAsk: number;
  /** Guests' Ask Doddy questions (`ask` sessions, ADR-587), for the whole service, per UTC day: their own pool, so guests can't use up `serviceDailyAsk`. */
  serviceDailyGuestAsk: number;
  /**
   * The browser chat's questions (`POST /v1/web/chat`), for the whole service, per UTC day: a pool of their own, so the
   * web chat and Ask Doddy on the iPhone don't draw from one. One person's daily total (`userDailyAsk`) is still shared.
   */
  serviceDailyWebChat: number;
  serviceDailyCalls: number;
  serviceMonthlyCalls: number;
  userConcurrency: number;
  serviceConcurrency: number;
  providerTimeoutMs: number;
  maxPages: number;
  pageSize: number;
  maxEvents: number;
  attemptTtlSeconds: number;
  maxBodyBytes: number;
}

export interface ComposioSettings {
  apiKey: string;
  authConfigId: string;
  toolkitVersion: string;
  completionMode: CompletionMode;
}

/** One online account (toolkit) that is set up on this server. Absent from the map: not set up. */
export interface ToolkitSettings {
  authConfigId: string;
  toolkitVersion: string;
}

/** Monid web search. Absent: web search shows as "not set up" and never runs. */
export interface MonidSettings {
  apiKey: string;
  baseUrl: string;
  /** Which fixed endpoint web search asks (DODDY_WEB_SEARCH_PROVIDER, decision 2026-11-14-web-search-exa). */
  webSearchProvider: WebSearchSource;
  /** Which fixed endpoint find_places and plan_evening ask (DODDY_PLACES_PROVIDER, 1 Dec 2026): anyapi by default. */
  placesProvider?: PlacesSource;
}

/**
 * Paying for things (x402). Off unless the owner sets a wallet: `wallet: "none"` is the default and
 * means no payment route can run. The Coinbase wallet is one optional choice, never an implied one.
 * Amounts are atomic USDC units (6 decimals).
 */
export interface PaymentsSettings {
  wallet: "none" | "coinbase_cdp";
  /** Defaults to the Base test network: real money needs an explicit `base`. */
  network: NetworkId;
  maxPerPayment: number;
  /** From this amount up, the person must also type the amount to confirm (enforced by the server). */
  confirmAmount: number;
  userDaily: number;
  serviceDaily: number;
  /**
   * Empty: any public https site, which only mock mode accepts. Live mode with a wallet refuses to start without
   * a list. Each payment still needs its own approvals: one to read the page, one to pay it.
   */
  allowedHosts: string[];
  /** Sites whose payment page addresses may keep a query string ("?..."). Empty: none may. */
  queryHosts: string[];
  /** Live mode with wallet "coinbase_cdp" only. */
  cdp: CdpSettings | null;
}

/** Claude through the Anthropic API (ADR-564). Doddy's own key; users never sign in. */
export interface ClaudeSettings {
  apiKey: string;
  model: string;
  /** research_now's model (DODDY_RESEARCH_MODEL). Absent: `model`. */
  researchModel?: string;
}

export interface Config {
  mode: Mode;
  env: Env;
  host: string;
  port: number;
  publicBaseUrl: string;
  appReturnUrl: string;
  /** PGlite data directory, used only when no DATABASE_URL is set (tests, mock mode, local development). */
  dbPath: string;
  /** Hosted Postgres (ADR-525). Null: PGlite at dbPath, which a host without a disk loses on restart. */
  databaseUrl: string | null;
  /** PEM of a private CA for the database's certificate; null uses the system's trusted CAs. */
  databaseCaCert: string | null;
  authMode: AuthMode;
  /**
   * The signing keys of owner-minted and device tokens, and of file links (`signed`; also accepted next to
   * Supabase in development when set): one key per purpose from DODDY_SESSION_SIGNING_KEY, with
   * DODDY_SESSION_SIGNING_KEY_PREVIOUS accepted for checking during a rotation (`signingKeys.ts`).
   */
  signingKeys: SigningKeys | null;
  /**
   * The keys of the three jobs that outlive owner tokens: account sessions (`POST /v1/session/account`), links to files Doddy
   * made, and the proof of an iPhone's earlier data (decision 2026-11-14-production-rules). The same keyring as `signingKeys`
   * wherever that is loaded. Under DODDY_ENV=production with Supabase sign-in, where `signingKeys` is always null, it is the
   * keyring of DODDY_SESSION_SIGNING_KEY when that is set, and nothing built from it accepts an owner-minted token or makes a
   * device session. Null: those three are not set up on this server.
   */
  accountKeys: SigningKeys | null;
  /**
   * Makes each iPhone's user id and an invite code's counter id (`deviceUserId`). DODDY_IDENTIFIER_KEY when
   * set, else the session signing key itself, so nothing moves at deploy. Not rotated with the signing keys.
   */
  identifierKey: Buffer | null;
  /** AES-256 key for the notes and conversations kept on request (ADR-603). Null: that feature says "not set up". */
  memoryKey: Buffer | null;
  /** Claude for chatting with your memory (ADR-603); defaults to a small, quick model. Null without an Anthropic key. */
  chatClaude: { apiKey: string; model: string } | null;
  /** Who may sign in with `POST /v1/session/device` (ADR-563). */
  deviceSignup: "off" | "first-device" | "open";
  /** Extra invite codes for device sign-in (ADR-563). */
  deviceInviteCodes: string[];
  /**
   * How many days an iPhone's join to another account lasts unless it signs in again with the same Apple or Google (decision
   * 2026-11-12-account-and-device-tokens, c). A plain number, 90 by default.
   */
  deviceJoinDays: number;
  /**
   * Whether the first iPhone to sign in may claim a server that has no owner yet (ADR-707). The app
   * is built from a public repository, so it can carry no secret for that first claim; instead the
   * operator opens the claim by hand. Default: `open` in mock mode, `closed` in live mode.
   */
  ownerClaim: OwnerClaim;
  /** Limits on invite codes (ADR-709): tries per client, sessions per code per day, iPhones per code. */
  inviteLimits: InviteLimits;
  /** Claude for writing, summaries and documents (ADR-564). Null: not set up. */
  claude: ClaudeSettings | null;
  /** Supabase Auth project origin for `supabase` mode (ADR-526): Apple and Google sign-in. */
  supabaseUrl: string | null;
  /** The Supabase project's https origin whenever SUPABASE_URL is set; the owner panel reads its users there. */
  supabaseProjectUrl: string | null;
  /** SUPABASE_SECRET_KEY: deleting a person's sign-in (ADR-818) and the owner panel's account list. Null: not set. */
  supabaseSecretKey: string | null;
  /**
   * The accounts that see the owner panel (decision 2026-11-09-usage-counts-on-by-default): Supabase
   * user ids or this server's own user ids, from DODDY_OWNER_ACCOUNTS. Empty: there is no owner panel.
   */
  ownerAccounts: string[];
  composio: ComposioSettings | null;
  /** Gmail, Drive, Notion, Todoist, Outlook: only toolkits with both an auth config and a pinned version. */
  toolkits: Partial<Record<ToolkitId, ToolkitSettings>>;
  /** Live mode only; mock mode uses the offline demo search. */
  monid: MonidSettings | null;
  /**
   * Flights (decision 2026-11-11-flights-kiwi-search-duffel-booking), live mode only. `kiwiUrl` null: no
   * Kiwi.com search. `duffelToken` null: no Duffel search or booking. Booking also needs `bookingEnabled`
   * and a Duffel test key.
   */
  flights: { kiwiUrl: string | null; duffelToken: string | null; duffelBaseUrl: string; bookingEnabled: boolean };
  /** Allegro's offer search (find_products), live mode only. Null: not set up. */
  allegro: { clientId: string; clientSecret: string; environment: "production" | "sandbox" } | null;
  payments: PaymentsSettings;
  /** Doddy Web (ADR-600). Null: no web routes and no web pages on this server. */
  web: WebSettings | null;
  /** `DODDY_TRUST_PROXY=1`: behind one proxy that appends the client to X-Forwarded-For (Render). */
  trustProxy: boolean;
  limits: Limits;
}

/**
 * Doddy Web (ADR-600): the browser app is served by this server, on its own origin, so its session
 * is a first-party cookie the page's scripts can't read.
 */
export interface WebSettings {
  /** The exact origin the web app is opened at (scheme, host, port). Unsafe requests must come from it. */
  origin: string;
  /** Folder with the built web app (`web/dist`). A missing folder serves a plain "not built" page. */
  distDir: string;
  /** Behind one proxy that appends the client to X-Forwarded-For (Render): use its last entry. */
  trustProxy: boolean;
  /** Sign-in tries per client address (an IPv6 /64) per quarter hour. */
  signInTriesPerClient: number;
  /**
   * Apple and Google sign-in on the web, through Supabase Auth (ADR-818). Null: the web signs in
   * with the iPhone's code only. Needs SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY; independent of
   * DODDY_AUTH_MODE (the iPhone keeps its own session).
   */
  social: WebSocialSettings | null;
}

export interface WebSocialSettings {
  /** https://<project-ref>.supabase.co */
  projectUrl: string;
  /** The project's publishable (anon) key: public by design, sent as `apikey` to Supabase Auth. */
  publishableKey: string;
  /** Sign-in buttons offered, in this order. */
  providers: ("google" | "apple")[];
  /** A Google or Apple account with no Doddy account may make one on the web, after saying so (DODDY_WEB_SIGNUP=open; off unless the owner sets it). */
  signup: boolean;
  /**
   * The project's secret key, used only to delete a person's Supabase Auth user when their Doddy
   * account is deleted. Null: the removal stays owed (and the deletion says so).
   */
  secretKey: string | null;
}

export class ConfigError extends Error {
  constructor(readonly problems: string[]) {
    super(`Invalid configuration: ${problems.join("; ")}`);
    this.name = "ConfigError";
  }
}

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "::1", "localhost"]);

export function isLoopbackHost(host: string): boolean {
  return LOOPBACK_HOSTS.has(host);
}

function isLoopbackUrl(url: URL): boolean {
  return isLoopbackHost(url.hostname.replace(/^\[|\]$/g, ""));
}

/**
 * What the start-up check reads: the settings as `loadConfig` resolved them, never a secret.
 * `ownerTokensBesideSupabase`: this server would accept an owner-minted token next to Supabase sign-in.
 * `deviceInviteCodes`: how many codes are set, not the codes.
 */
export interface ProductionRuleFacts {
  mode: Mode;
  host: string;
  env: Env;
  authMode: AuthMode;
  ownerTokensBesideSupabase: boolean;
  deviceSignup: "off" | "first-device" | "open";
  deviceInviteCodes: number;
  ownerClaim: OwnerClaim;
  completionMode: CompletionMode;
}

/**
 * Live on a host that is not loopback means production rules (decision 2026-11-12-account-and-device-tokens, part a): where
 * the server runs decides, not DODDY_ENV. The same test the database check uses for "reachable from outside".
 */
export function appliesProductionRules(mode: Mode, host: string): boolean {
  return mode === "live" && !isLoopbackHost(host);
}

const WHERE = "when DODDY_MODE=live and DODDY_HOST is not loopback";

/**
 * The problems production rules find, one line each, in the order of the decision's list. A line names the setting and the
 * state it has to be in, never the state it is in and never a value. Nothing is found for a mock server or a loopback host.
 */
export function productionRuleProblems(facts: ProductionRuleFacts): string[] {
  if (!appliesProductionRules(facts.mode, facts.host)) return [];
  const found: string[] = [];
  if (facts.env !== "production") found.push(`DODDY_ENV must be production ${WHERE}`);
  if (facts.authMode === "signed") found.push(`DODDY_AUTH_MODE must be supabase ${WHERE}`);
  if (facts.ownerTokensBesideSupabase) {
    found.push(`Owner-minted tokens beside Supabase sign-in are not allowed ${WHERE} (DODDY_SESSION_SIGNING_KEY with DODDY_ENV other than production turns them on)`);
  }
  if (facts.deviceSignup !== "off") found.push(`DODDY_DEVICE_SIGNUP must be off ${WHERE}`);
  if (facts.deviceInviteCodes > 0) found.push(`DODDY_DEVICE_INVITE_CODES must be unset ${WHERE}`);
  if (facts.ownerClaim === "open") found.push(`DODDY_OWNER_CLAIM must be closed or unset ${WHERE}`);
  if (facts.completionMode === "callback") found.push(`COMPOSIO_COMPLETION_MODE must be verifier ${WHERE}`);
  return found;
}

const intSetting = (fallback: number, min: number, max: number) =>
  z.preprocess(
    (v) => (v === undefined || v === "" ? fallback : Number(v)),
    z.number().int().min(min).max(max),
  );

const EnvSchema = z.object({
  DODDY_MODE: z.enum(["mock", "live"]).default("mock"),
  DODDY_ENV: z.enum(["development", "test", "production"]).default("development"),
  DODDY_HOST: z.string().min(1).default("127.0.0.1"),
  DODDY_PORT: intSetting(8787, 1, 65535),
  DODDY_PUBLIC_BASE_URL: z.string().optional(),
  DODDY_APP_RETURN_URL: z.string().default("doddy-dev://connected-apps/return"),
  DODDY_DB_PATH: z.string().min(1).default("./data/doddy-backend.pglite"),
  DATABASE_URL: z.string().optional(),
  DATABASE_CA_CERT: z.string().optional(),
  DODDY_AUTH_MODE: z.enum(["dev", "signed", "supabase"]).default("dev"),
  SUPABASE_URL: z.string().optional(),
  DODDY_SESSION_SIGNING_KEY: z.string().optional(),
  /** The signing key this one replaced, accepted for checking only, during a rotation. Removed once the longest token has run out. */
  DODDY_SESSION_SIGNING_KEY_PREVIOUS: z.string().optional(),
  /** Makes each iPhone's user id (`deviceUserId`). Unset: the session signing key, as before. Pin it to the signing key's value before rotating that. */
  DODDY_IDENTIFIER_KEY: z.string().optional(),
  /** Encrypts the notes and conversations a person chooses to keep on the server (ADR-603): base64 of exactly 32 random bytes. */
  DODDY_MEMORY_KEY: z.string().optional(),
  /** The model that answers questions about your own notes and conversations (ADR-603). */
  DODDY_CHAT_MODEL: z.string().default("claude-haiku-5-5"),
  /** Device sign-in for the beta (ADR-563): `first-device` = the first iPhone owns the server. */
  DODDY_DEVICE_SIGNUP: z.enum(["off", "first-device", "open"]).default("off"),
  /** Extra invite codes for more devices (ADR-563), comma-separated. */
  DODDY_DEVICE_INVITE_CODES: z.string().optional(),
  /** Days an iPhone's join to another account lasts unless it signs in again with the same Apple or Google (1 to 3650). */
  DODDY_DEVICE_JOIN_DAYS: intSetting(90, 1, 3_650),
  /**
   * `open` | `closed` (ADR-707): may the first iPhone to sign in claim a server with no owner yet?
   * Read as text so a wrong value is reported by name below. Unset or empty: the default, which is
   * `open` in mock mode and `closed` in live mode.
   */
  DODDY_OWNER_CLAIM: z.string().optional(),
  /** Who sees the owner panel (decision 2026-11-09-usage-counts-on-by-default): account ids, comma-separated. */
  DODDY_OWNER_ACCOUNTS: z.string().optional(),
  /** Invite codes (ADR-709): tries per client per hour, sessions per code per UTC day, iPhones per code. */
  DODDY_INVITE_TRIES_PER_CLIENT: intSetting(20, 1, 1_000),
  DODDY_INVITE_SESSIONS_PER_CODE_PER_DAY: intSetting(20, 1, 10_000),
  DODDY_INVITE_DEVICES_PER_CODE: intSetting(5, 1, 100),
  /** Claude for writing, summaries and documents (ADR-564). Empty: those tools say "not set up". */
  ANTHROPIC_API_KEY: z.string().optional(),
  DODDY_CLAUDE_MODEL: z.string().default("claude-sonnet-5-5"),
  DODDY_LIMIT_USER_DAILY_CLAUDE: intSetting(40, 1, 10_000),
  DODDY_LIMIT_SERVICE_DAILY_CLAUDE: intSetting(100, 1, 100_000),
  /** A document counts as this many Claude runs against both daily caps, and at most this many are made at once (ADR-710). */
  DODDY_DOCUMENT_CLAUDE_UNITS: intSetting(5, 1, 50),
  /** research_now: Claude searching the web and reading pages in the conversation, its own model and daily limit per person. */
  DODDY_RESEARCH_MODEL: z.string().default("claude-sonnet-5-5"),
  DODDY_LIMIT_USER_DAILY_RESEARCH: intSetting(40, 1, 10_000),
  DODDY_LIMIT_USER_DOCUMENT_JOBS: intSetting(1, 1, 10),
  DODDY_LIMIT_SERVICE_DOCUMENT_JOBS: intSetting(3, 1, 50),
  /** Ask Doddy (ADR-587): typed questions answered by Claude. */
  DODDY_LIMIT_USER_DAILY_ASK: intSetting(50, 1, 10_000),
  DODDY_LIMIT_SERVICE_DAILY_ASK: intSetting(500, 1, 1_000_000),
  DODDY_LIMIT_SERVICE_DAILY_GUEST_ASK: intSetting(100, 1, 1_000_000),
  /** The browser chat's own server-wide pool; each person's daily total (DODDY_LIMIT_USER_DAILY_ASK) is shared with Ask Doddy. */
  DODDY_LIMIT_SERVICE_DAILY_WEB_CHAT: intSetting(200, 1, 1_000_000),
  COMPOSIO_API_KEY: z.string().optional(),
  COMPOSIO_GOOGLECALENDAR_AUTH_CONFIG_ID: z.string().optional(),
  COMPOSIO_GOOGLECALENDAR_TOOLKIT_VERSION: z.string().optional(),
  COMPOSIO_COMPLETION_MODE: z.enum(["verifier", "callback"]).default("verifier"),
  DODDY_LIMIT_USER_DAILY_READS: intSetting(30, 1, 10_000),
  DODDY_LIMIT_USER_DAILY_TOOL_RUNS: intSetting(100, 1, 10_000),
  COMPOSIO_GMAIL_AUTH_CONFIG_ID: z.string().optional(),
  COMPOSIO_GMAIL_TOOLKIT_VERSION: z.string().optional(),
  COMPOSIO_GOOGLEDRIVE_AUTH_CONFIG_ID: z.string().optional(),
  COMPOSIO_GOOGLEDRIVE_TOOLKIT_VERSION: z.string().optional(),
  COMPOSIO_NOTION_AUTH_CONFIG_ID: z.string().optional(),
  COMPOSIO_NOTION_TOOLKIT_VERSION: z.string().optional(),
  COMPOSIO_TODOIST_AUTH_CONFIG_ID: z.string().optional(),
  COMPOSIO_TODOIST_TOOLKIT_VERSION: z.string().optional(),
  COMPOSIO_OUTLOOK_AUTH_CONFIG_ID: z.string().optional(),
  COMPOSIO_OUTLOOK_TOOLKIT_VERSION: z.string().optional(),
  MONID_API_KEY: z.string().optional(),
  MONID_BASE_URL: z.string().default(MONID_DEFAULT_BASE_URL),
  /** exa (default) or search1api: a switch back without a code change (decision 2026-11-14-web-search-exa). */
  DODDY_WEB_SEARCH_PROVIDER: z.enum(WEB_SEARCH_PROVIDERS).default(DEFAULT_WEB_SEARCH_PROVIDER),
  /** anyapi (Google Maps, default since 1 Dec 2026) or litescrape (the old alpha listings): a switch back without a code change. */
  DODDY_PLACES_PROVIDER: z.enum(PLACES_PROVIDERS).default(DEFAULT_PLACES_PROVIDER),
  /** Flights (decision 2026-11-11-flights-kiwi-search-duffel-booking). Each is off until the owner sets it. */
  FLIGHT_SEARCH_ENABLED: z.enum(["0", "1"]).default("0"),
  KIWI_MCP_URL: z.string().default(KIWI_DEFAULT_URL),
  DUFFEL_ACCESS_TOKEN: z.string().optional(),
  DUFFEL_BASE_URL: z.string().default(DUFFEL_DEFAULT_URL),
  FLIGHT_BOOKING_ENABLED: z.enum(["0", "1"]).default("0"),
  /** Allegro's offer search for find_products (decision 2026-11-29-doddy-does-more-on-his-own). Off until the owner sets both. */
  ALLEGRO_CLIENT_ID: z.string().optional(),
  ALLEGRO_CLIENT_SECRET: z.string().optional(),
  ALLEGRO_ENVIRONMENT: z.enum(["production", "sandbox"]).default("production"),
  DODDY_PAYMENTS_WALLET: z.enum(["none", "coinbase_cdp"]).default("none"),
  DODDY_PAYMENTS_NETWORK: z.enum(NETWORK_IDS).default("base-sepolia"),
  DODDY_PAYMENTS_MAX_PER_PAYMENT_USDC: z.string().default("0.25"),
  DODDY_PAYMENTS_CONFIRM_AMOUNT_USDC: z.string().default("0.10"),
  DODDY_PAYMENTS_USER_DAILY_USDC: z.string().default("1.00"),
  DODDY_PAYMENTS_SERVICE_DAILY_USDC: z.string().default("5.00"),
  DODDY_PAYMENTS_ALLOWED_HOSTS: z.string().default(""),
  DODDY_PAYMENTS_QUERY_HOSTS: z.string().default(""),
  CDP_API_KEY_ID: z.string().optional(),
  CDP_API_KEY_SECRET: z.string().optional(),
  CDP_WALLET_SECRET: z.string().optional(),
  CDP_PAYMENT_ACCOUNT_ADDRESS: z.string().optional(),
  DODDY_LIMIT_USER_DAILY_WEB_SEARCHES: intSetting(30, 1, 10_000),
  DODDY_LIMIT_SERVICE_DAILY_WEB_SEARCHES: intSetting(200, 1, 100_000),
  DODDY_LIMIT_SERVICE_DAILY_CALLS: intSetting(300, 1, 1_000_000),
  DODDY_LIMIT_SERVICE_MONTHLY_CALLS: intSetting(3_000, 1, 10_000_000),
  DODDY_LIMIT_USER_CONCURRENCY: intSetting(1, 1, 10),
  DODDY_LIMIT_SERVICE_CONCURRENCY: intSetting(4, 1, 100),
  DODDY_PROVIDER_TIMEOUT_MS: intSetting(10_000, 1_000, 60_000),
  DODDY_MAX_PAGES: intSetting(3, 1, 10),
  DODDY_PAGE_SIZE: intSetting(50, 1, 250),
  DODDY_MAX_EVENTS: intSetting(100, 1, 500),
  DODDY_ATTEMPT_TTL_SECONDS: intSetting(600, 60, 3_600),
  /** Doddy Web (ADR-600): the origin the browser app is opened at. Empty: the web app is off. */
  DODDY_WEB_ORIGIN: z.string().optional(),
  DODDY_WEB_DIST: z.string().default("../web/dist"),
  DODDY_TRUST_PROXY: z.enum(["0", "1"]).default("0"),
  /** Sign-in tries per client per quarter hour (raise it for an office behind one address). */
  DODDY_WEB_SIGNIN_TRIES_PER_CLIENT: intSetting(10, 1, 1_000),
  /** Apple and Google sign-in on the web (ADR-818): the Supabase project's publishable key. Empty: off. */
  SUPABASE_PUBLISHABLE_KEY: z.string().optional(),
  /** Which buttons the web shows, comma-separated: google, apple. */
  DODDY_WEB_SIGNIN_PROVIDERS: z.string().default("google,apple"),
  /**
   * `off` (the default): a Google or Apple account signs in on the web only to an account that already exists, and a new person is
   * asked to make theirs in the iPhone app first (decision 2026-11-12-voice-token-fair-share). `open`: it can make one on the web (owner, 3 Nov 2026).
   */
  DODDY_WEB_SIGNUP: z.enum(["open", "off"]).default("off"),
  /** Server only, never the web app: deletes a person's Supabase Auth user when their account is deleted. */
  SUPABASE_SECRET_KEY: z.string().optional(),
});

/** Custom scheme (`doddy-dev://…`) or https. No query, no fragment: the server adds its own parameters. */
function validateReturnUrl(raw: string, problems: string[]): void {
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    problems.push("DODDY_APP_RETURN_URL is not a URL");
    return;
  }
  const customScheme = /^doddy(-[a-z]+)?:$/.test(url.protocol);
  if (!customScheme && url.protocol !== "https:") {
    problems.push("DODDY_APP_RETURN_URL must use https or a doddy custom scheme");
  }
  if (url.search || url.hash) problems.push("DODDY_APP_RETURN_URL must not contain a query or fragment");
}

export function loadConfig(source: NodeJS.ProcessEnv = process.env): Config {
  const parsed = EnvSchema.safeParse(source);
  if (!parsed.success) {
    throw new ConfigError(parsed.error.issues.map((i) => `${i.path.join(".")} is invalid`));
  }
  const e = parsed.data;
  const problems: string[] = [];

  validateReturnUrl(e.DODDY_APP_RETURN_URL, problems);

  const publicBaseUrl = e.DODDY_PUBLIC_BASE_URL ?? `http://${e.DODDY_HOST}:${e.DODDY_PORT}`;
  try {
    const url = new URL(publicBaseUrl);
    if (url.protocol !== "https:" && !(url.protocol === "http:" && isLoopbackUrl(url))) {
      problems.push("DODDY_PUBLIC_BASE_URL must be https outside loopback development");
    }
    if (url.pathname !== "/" || url.search || url.hash) {
      problems.push("DODDY_PUBLIC_BASE_URL must be an origin without a path");
    }
  } catch {
    problems.push("DODDY_PUBLIC_BASE_URL is not a URL");
  }

  // Test identities exist only for loopback mock runs. They can never authenticate a live request.
  if (e.DODDY_AUTH_MODE === "dev") {
    if (e.DODDY_MODE !== "mock") problems.push("DODDY_AUTH_MODE=dev is only allowed with DODDY_MODE=mock");
    if (e.DODDY_ENV === "production") problems.push("DODDY_AUTH_MODE=dev is not allowed in production");
    if (!isLoopbackHost(e.DODDY_HOST)) problems.push("DODDY_AUTH_MODE=dev requires a loopback DODDY_HOST");
  }

  let signingKeys: SigningKeys | null = null;
  let accountKeys: SigningKeys | null = null;
  let masterKey: Buffer | null = null;
  // In supabase mode the owner's minted tokens keep working in development only, while the app
  // gets Apple and Google sign-in; production accepts Supabase sign-ins alone.
  const ownerTokens =
    e.DODDY_AUTH_MODE === "signed" ||
    (e.DODDY_AUTH_MODE === "supabase" && e.DODDY_ENV !== "production" && (e.DODDY_SESSION_SIGNING_KEY ?? "").trim() !== "");
  // Production with Supabase sign-in loads the same key for the three jobs that outlive owner tokens (`accountKeys`), and for
  // nothing else: `signingKeys`, which owner-minted tokens and device sign-in need, stays null there. Without the key, as
  // before, those three are not set up (decision 2026-11-14-production-rules).
  const accountSessionsOnly = !ownerTokens && e.DODDY_AUTH_MODE === "supabase" && e.DODDY_ENV === "production" && (e.DODDY_SESSION_SIGNING_KEY ?? "").trim() !== "";
  if (ownerTokens || accountSessionsOnly) {
    const key = e.DODDY_SESSION_SIGNING_KEY ? Buffer.from(e.DODDY_SESSION_SIGNING_KEY, "base64") : null;
    if (!key || key.length < 32) {
      problems.push("DODDY_SESSION_SIGNING_KEY must be base64 of at least 32 random bytes");
    } else {
      masterKey = key;
    }
    // The key this one replaced, for checking only (`signingKeys.ts`). Only the setting's name is reported, never a value.
    let previous: Buffer | null = null;
    const previousText = (e.DODDY_SESSION_SIGNING_KEY_PREVIOUS ?? "").trim();
    if (previousText !== "") {
      // A rotation under way with no identifier key would move every iPhone's user id with the signing key (the voice
      // token server refuses the same way): the identifier key must be set first, to the value the signing key had.
      if ((e.DODDY_IDENTIFIER_KEY ?? "").trim() === "") {
        problems.push("DODDY_SESSION_SIGNING_KEY_PREVIOUS needs DODDY_IDENTIFIER_KEY: set it to the value DODDY_SESSION_SIGNING_KEY had before the rotation, so identifiers stay as they were");
      }
      const decoded = Buffer.from(previousText, "base64");
      if (decoded.length < 32) {
        problems.push("DODDY_SESSION_SIGNING_KEY_PREVIOUS must be base64 of at least 32 random bytes");
      } else if (masterKey?.equals(decoded)) {
        problems.push("DODDY_SESSION_SIGNING_KEY_PREVIOUS must be a different key from DODDY_SESSION_SIGNING_KEY");
      } else {
        previous = decoded;
      }
    }
    if (masterKey) {
      accountKeys = new SigningKeys(masterKey, previous);
      if (ownerTokens) signingKeys = accountKeys;
    }
  }
  // Identifiers (an iPhone's user id) come from their own key, so a rotation of the signing keys moves nobody's
  // data. Unset, it is the signing key itself, the same bytes as before keys per purpose.
  let identifierKey: Buffer | null = masterKey;
  const identifierText = (e.DODDY_IDENTIFIER_KEY ?? "").trim();
  if (identifierText !== "") {
    const decoded = Buffer.from(identifierText, "base64");
    if (decoded.length < 32) problems.push("DODDY_IDENTIFIER_KEY must be base64 of at least 32 random bytes");
    else identifierKey = decoded;
  }

  // Device sessions (ADR-563): the app signs itself in with a device ID and the beta invite code,
  // and gets an owner-format token signed with DODDY_SESSION_SIGNING_KEY. Development only.
  const deviceInviteCodes = (e.DODDY_DEVICE_INVITE_CODES ?? "")
    .split(",")
    .map((code) => code.trim())
    .filter((code) => code !== "");
  if (deviceInviteCodes.length > 0 || e.DODDY_DEVICE_SIGNUP !== "off") {
    if (e.DODDY_ENV === "production") problems.push("Device sign-in is for the beta in development only; production uses Supabase sign-in");
    if (!ownerTokens) problems.push("Device sign-in needs DODDY_SESSION_SIGNING_KEY (auth mode signed, or supabase in development)");
    if (deviceInviteCodes.some((code) => !/^[A-Za-z0-9_-]{8,64}$/.test(code))) {
      problems.push("DODDY_DEVICE_INVITE_CODES must be 8 to 64 letters, digits, - or _ each");
    }
  }

  // SUPABASE_URL is read for supabase mode (ADR-526) and for Apple and Google on the web (ADR-818).
  const publishableKey = (e.SUPABASE_PUBLISHABLE_KEY ?? "").trim();
  // Who may claim a server that has no owner yet (ADR-707). Unset: open for mock runs (tests, demos),
  // closed for a live server, where an empty owner row after a wipe, a restore or a changed
  // DATABASE_URL would otherwise make the first caller to post any device ID the owner. Only the
  // setting's name is reported when it is wrong, never a value.
  let ownerClaim: OwnerClaim = e.DODDY_MODE === "live" ? "closed" : "open";
  const claimSetting = (e.DODDY_OWNER_CLAIM ?? "").trim().toLowerCase();
  if (claimSetting === "open" || claimSetting === "closed") ownerClaim = claimSetting;
  else if (claimSetting !== "") problems.push("DODDY_OWNER_CLAIM must be open or closed");

  let supabaseUrl: string | null = null;
  let supabaseOrigin: string | null = null;
  if (e.DODDY_AUTH_MODE === "supabase" || publishableKey !== "") {
    const raw = (e.SUPABASE_URL ?? "").trim();
    let parsed: URL | null = null;
    try {
      parsed = raw ? new URL(raw) : null;
    } catch {
      parsed = null;
    }
    if (!parsed || parsed.protocol !== "https:" || parsed.username || parsed.password || parsed.search || parsed.hash || (parsed.pathname !== "/" && parsed.pathname !== "")) {
      problems.push("SUPABASE_URL must be the project's https origin, e.g. https://<project-ref>.supabase.co");
    } else {
      supabaseOrigin = parsed.origin;
      if (e.DODDY_AUTH_MODE === "supabase") supabaseUrl = parsed.origin;
    }
  }
  if (publishableKey !== "" && !/^(sb_publishable_[A-Za-z0-9_-]{10,200}|eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/.test(publishableKey)) {
    problems.push("SUPABASE_PUBLISHABLE_KEY must be the project's publishable key (sb_publishable_…) or its legacy anon key, never the secret key");
  }
  if (publishableKey.startsWith("sb_secret_")) problems.push("SUPABASE_PUBLISHABLE_KEY is a secret key: use the publishable one");
  const secretKey = (e.SUPABASE_SECRET_KEY ?? "").trim();
  if (secretKey !== "" && !/^(sb_secret_[A-Za-z0-9_-]{10,200}|eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/.test(secretKey)) {
    problems.push("SUPABASE_SECRET_KEY must be the project's secret key (sb_secret_…) or its legacy service_role key");
  }
  if (secretKey !== "" && secretKey === publishableKey) problems.push("SUPABASE_SECRET_KEY and SUPABASE_PUBLISHABLE_KEY must differ");
  const ownerAccounts: string[] = [];
  for (const raw of (e.DODDY_OWNER_ACCOUNTS ?? "").split(",").map((v) => v.trim().toLowerCase()).filter(Boolean)) {
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(raw)) problems.push("DODDY_OWNER_ACCOUNTS must be account ids (UUIDs), comma-separated");
    else if (!ownerAccounts.includes(raw)) ownerAccounts.push(raw);
  }
  const socialProviders: ("google" | "apple")[] = [];
  for (const raw of e.DODDY_WEB_SIGNIN_PROVIDERS.split(",").map((p) => p.trim().toLowerCase()).filter(Boolean)) {
    if (raw !== "google" && raw !== "apple") problems.push(`DODDY_WEB_SIGNIN_PROVIDERS: unknown sign-in "${raw}" (google, apple)`);
    else if (!socialProviders.includes(raw)) socialProviders.push(raw);
  }

  // Live mode needs Composio (accounts) or Monid (web search), or both. Composio is optional: a
  // server can run web search only, and the accounts then show "Not set up" (never demo data).
  let composio: ComposioSettings | null = null;
  const composioNames = ["COMPOSIO_API_KEY", "COMPOSIO_GOOGLECALENDAR_AUTH_CONFIG_ID", "COMPOSIO_GOOGLECALENDAR_TOOLKIT_VERSION"] as const;
  const composioGiven = composioNames.some((name) => (e[name] ?? "").trim() !== "");
  if (e.DODDY_MODE === "live") {
    if (e.DODDY_ENV === "production" && e.DODDY_AUTH_MODE !== "supabase") {
      // Owner-minted tokens are for one owner in development. Production needs real sign-in:
      // Apple or Google through Supabase Auth (ADR-526).
      problems.push("DODDY_MODE=live with DODDY_ENV=production requires DODDY_AUTH_MODE=supabase (Apple or Google sign-in)");
    }
    if (e.DODDY_AUTH_MODE === "dev") problems.push("DODDY_MODE=live requires DODDY_AUTH_MODE=signed or supabase");
    if (!composioGiven && (e.MONID_API_KEY ?? "").trim() === "") {
      problems.push("DODDY_MODE=live needs Composio (COMPOSIO_API_KEY and the Google Calendar pair) or MONID_API_KEY");
    }
    // Half a Composio setup is a mistake, not a feature: all three or none.
    const missing = composioGiven ? composioNames.filter((name) => !e[name] || e[name]!.trim() === "") : [];
    for (const name of missing) problems.push(`${name} is required when Composio is set up in live mode`);
    if (e.COMPOSIO_GOOGLECALENDAR_TOOLKIT_VERSION && !/^\d{8}_\d{2}$/.test(e.COMPOSIO_GOOGLECALENDAR_TOOLKIT_VERSION)) {
      problems.push("COMPOSIO_GOOGLECALENDAR_TOOLKIT_VERSION must be a pinned version like 20250909_00, not 'latest'");
    }
    // On a live host that is not loopback the production rules below report it, once.
    if (e.COMPOSIO_COMPLETION_MODE === "callback" && e.DODDY_ENV !== "development" && !appliesProductionRules(e.DODDY_MODE, e.DODDY_HOST)) {
      problems.push("COMPOSIO_COMPLETION_MODE=callback is only allowed for single-owner development; use verifier");
    }
    if (composioGiven && missing.length === 0) {
      composio = {
        apiKey: e.COMPOSIO_API_KEY!,
        authConfigId: e.COMPOSIO_GOOGLECALENDAR_AUTH_CONFIG_ID!,
        toolkitVersion: e.COMPOSIO_GOOGLECALENDAR_TOOLKIT_VERSION!,
        completionMode: e.COMPOSIO_COMPLETION_MODE,
      };
    }
  }

  // Online accounts. Each toolkit needs both values; half a setup is a mistake, not a feature.
  const toolkits: Partial<Record<ToolkitId, ToolkitSettings>> = {};
  for (const id of TOOLKIT_IDS) {
    const prefix = `COMPOSIO_${id.toUpperCase()}`;
    const authConfigId = (source[`${prefix}_AUTH_CONFIG_ID`] ?? "").trim();
    const toolkitVersion = (source[`${prefix}_TOOLKIT_VERSION`] ?? "").trim();
    if (authConfigId === "" && toolkitVersion === "") continue;
    if (e.DODDY_MODE !== "live") continue; // mock mode never uses Composio settings
    if (authConfigId === "") problems.push(`${prefix}_AUTH_CONFIG_ID is required when ${prefix}_TOOLKIT_VERSION is set`);
    else if (toolkitVersion === "") problems.push(`${prefix}_TOOLKIT_VERSION is required when ${prefix}_AUTH_CONFIG_ID is set`);
    else if (!/^\d{8}_\d{2}$/.test(toolkitVersion)) problems.push(`${prefix}_TOOLKIT_VERSION must be a pinned version like 20250909_00, not 'latest'`);
    else if (!e.COMPOSIO_API_KEY) problems.push("COMPOSIO_API_KEY is required in live mode");
    else toolkits[id] = { authConfigId, toolkitVersion };
  }

  // Web search. Optional in live mode; mock mode never calls Monid.
  let monid: MonidSettings | null = null;
  const monidKey = (e.MONID_API_KEY ?? "").trim();
  if (e.DODDY_MODE === "live" && monidKey !== "") {
    if (!/^monid_[a-z]+_[A-Za-z0-9_-]{8,}$/.test(monidKey)) problems.push("MONID_API_KEY must look like monid_<stage>_<secret>");
    let base: URL | null = null;
    try {
      base = new URL(e.MONID_BASE_URL);
    } catch {
      problems.push("MONID_BASE_URL is not a URL");
    }
    if (base && (base.protocol !== "https:" || base.pathname !== "/" || base.search || base.hash)) {
      problems.push("MONID_BASE_URL must be an https origin without a path");
    }
    if (base) monid = { apiKey: monidKey, baseUrl: base.origin, webSearchProvider: e.DODDY_WEB_SEARCH_PROVIDER, placesProvider: e.DODDY_PLACES_PROVIDER };
  }

  // Flights (decision 2026-11-11-flights-kiwi-search-duffel-booking). Live mode only; each part off by default.
  const httpsOrigin = (name: string, value: string): string | null => {
    try {
      const url = new URL(value);
      if (url.protocol === "https:" && (url.pathname === "/" || url.pathname === "")) return url.origin;
    } catch {
      // reported below
    }
    problems.push(`${name} must be an https origin without a path`);
    return null;
  };
  const duffelToken = e.DODDY_MODE === "live" ? (e.DUFFEL_ACCESS_TOKEN ?? "").trim() : "";
  if (duffelToken !== "" && !/^duffel_(test|live)_[A-Za-z0-9_-]{8,}$/.test(duffelToken)) problems.push("DUFFEL_ACCESS_TOKEN must look like duffel_test_… or duffel_live_…");
  const flights = {
    kiwiUrl: e.DODDY_MODE === "live" && e.FLIGHT_SEARCH_ENABLED === "1" ? httpsOrigin("KIWI_MCP_URL", e.KIWI_MCP_URL) : null,
    duffelToken: duffelToken !== "" ? duffelToken : null,
    duffelBaseUrl: httpsOrigin("DUFFEL_BASE_URL", e.DUFFEL_BASE_URL) ?? DUFFEL_DEFAULT_URL,
    bookingEnabled: e.FLIGHT_BOOKING_ENABLED === "1",
  };
  const allegroId = e.DODDY_MODE === "live" ? (e.ALLEGRO_CLIENT_ID ?? "").trim() : "";
  const allegroSecret = e.DODDY_MODE === "live" ? (e.ALLEGRO_CLIENT_SECRET ?? "").trim() : "";
  if ((allegroId === "") !== (allegroSecret === "")) problems.push("ALLEGRO_CLIENT_ID and ALLEGRO_CLIENT_SECRET are set together or not at all");
  const allegro = allegroId !== "" && allegroSecret !== "" ? { clientId: allegroId, clientSecret: allegroSecret, environment: e.ALLEGRO_ENVIRONMENT } : null;


  // Claude (ADR-564). Live mode only; mock mode answers with offline demo text.
  const claudeKey = e.DODDY_MODE === "live" ? (e.ANTHROPIC_API_KEY ?? "").trim() : "";
  if (claudeKey !== "" && !/^sk-ant-[A-Za-z0-9_-]{8,}$/.test(claudeKey)) problems.push("ANTHROPIC_API_KEY must look like sk-ant-…");
  if (!/^claude-[a-z0-9-]{3,60}$/.test(e.DODDY_CLAUDE_MODEL)) problems.push("DODDY_CLAUDE_MODEL must be a Claude model ID such as claude-sonnet-5-5");
  if (!/^claude-[a-z0-9-]{3,60}$/.test(e.DODDY_CHAT_MODEL)) problems.push("DODDY_CHAT_MODEL must be a Claude model ID such as claude-haiku-5-5");
  if (!/^claude-[a-z0-9-]{3,60}$/.test(e.DODDY_RESEARCH_MODEL)) problems.push("DODDY_RESEARCH_MODEL must be a Claude model ID such as claude-sonnet-5-5");
  // The key for kept notes and conversations. A fixed throwaway demo key (published in this repository,
  // so never a secret) is used only for a mock-mode demo with no hosted database and outside production;
  // anywhere else there is no key until the owner sets one, and the feature then says "not set up".
  let memoryKey: Buffer | null = e.DODDY_MODE === "mock" && e.DODDY_ENV !== "production" && !(e.DATABASE_URL ?? "").trim() ? Buffer.alloc(32, 9) : null;
  if ((e.DODDY_MEMORY_KEY ?? "").trim() !== "") {
    const key = Buffer.from(e.DODDY_MEMORY_KEY!.trim(), "base64");
    if (key.length !== 32) problems.push("DODDY_MEMORY_KEY must be base64 of exactly 32 random bytes");
    else memoryKey = key;
  }

  // Doddy Web (ADR-600). Off unless an origin is given; https outside loopback development.
  let web: WebSettings | null = null;
  const webOrigin = (e.DODDY_WEB_ORIGIN ?? "").trim();
  if (webOrigin !== "") {
    let parsed: URL | null = null;
    try {
      parsed = new URL(webOrigin);
    } catch {
      parsed = null;
    }
    if (!parsed || parsed.username || parsed.password || parsed.search || parsed.hash || (parsed.pathname !== "/" && parsed.pathname !== "")) {
      problems.push("DODDY_WEB_ORIGIN must be an origin without a path, e.g. https://app.doddy.lol");
    } else if (parsed.protocol !== "https:" && !(parsed.protocol === "http:" && isLoopbackUrl(parsed))) {
      problems.push("DODDY_WEB_ORIGIN must be https outside loopback development");
    } else {
      const social: WebSocialSettings | null =
        publishableKey !== "" && supabaseOrigin && socialProviders.length > 0 ? { projectUrl: supabaseOrigin, publishableKey, providers: socialProviders, signup: e.DODDY_WEB_SIGNUP === "open", secretKey: secretKey || null }
          : null;
      web = { origin: parsed.origin, distDir: e.DODDY_WEB_DIST, trustProxy: e.DODDY_TRUST_PROXY === "1", signInTriesPerClient: e.DODDY_WEB_SIGNIN_TRIES_PER_CLIENT, social };
    }
  }

  const databaseUrl = e.DATABASE_URL?.trim() ? e.DATABASE_URL.trim() : null;
  if (databaseUrl !== null && !/^postgres(ql)?:\/\/\S+$/.test(databaseUrl)) {
    problems.push("DATABASE_URL must be a postgres:// connection string");
  }
  // Production keeps its data: a file on an instance disk is lost on every restart of most hosts.
  if (e.DODDY_ENV === "production" && databaseUrl === null) problems.push("DATABASE_URL is required in production");
  // Live and reachable from outside (the hosted service runs DODDY_ENV=development): a local PGlite
  // file would be lost on a restart, taking the device owner and the daily caps with it, so the
  // first caller afterwards would own the server. Loopback development may still use PGlite.
  else if (e.DODDY_MODE === "live" && databaseUrl === null && !isLoopbackHost(e.DODDY_HOST)) {
    problems.push("DATABASE_URL is required when DODDY_MODE=live and DODDY_HOST isn't loopback");
  }

  // Paying for things (x402): off unless the owner sets a wallet.
  const payments = loadPayments(e, problems);

  // Live on a host that is not loopback means production rules, whatever DODDY_ENV says (decision
  // 2026-11-12-account-and-device-tokens, part a). Each line names a setting, never its value.
  problems.push(
    ...productionRuleProblems({
      mode: e.DODDY_MODE,
      host: e.DODDY_HOST,
      env: e.DODDY_ENV,
      authMode: e.DODDY_AUTH_MODE,
      ownerTokensBesideSupabase: ownerTokens && e.DODDY_AUTH_MODE === "supabase",
      deviceSignup: e.DODDY_DEVICE_SIGNUP,
      deviceInviteCodes: deviceInviteCodes.length,
      ownerClaim,
      completionMode: e.COMPOSIO_COMPLETION_MODE,
    }),
  );

  if (problems.length > 0) throw new ConfigError(problems);

  return {
    mode: e.DODDY_MODE,
    env: e.DODDY_ENV,
    host: e.DODDY_HOST,
    port: e.DODDY_PORT,
    publicBaseUrl: publicBaseUrl.replace(/\/$/, ""),
    appReturnUrl: e.DODDY_APP_RETURN_URL,
    dbPath: e.DODDY_DB_PATH,
    databaseUrl,
    databaseCaCert: e.DATABASE_CA_CERT?.trim() ? e.DATABASE_CA_CERT.trim().replace(/\\n/g, "\n") : null,
    authMode: e.DODDY_AUTH_MODE,
    signingKeys,
    accountKeys,
    identifierKey,
    memoryKey,
    deviceSignup: e.DODDY_DEVICE_SIGNUP,
    deviceInviteCodes,
    deviceJoinDays: e.DODDY_DEVICE_JOIN_DAYS,
    ownerClaim,
    inviteLimits: {
      triesPerClientPerHour: e.DODDY_INVITE_TRIES_PER_CLIENT,
      sessionsPerCodePerDay: e.DODDY_INVITE_SESSIONS_PER_CODE_PER_DAY,
      devicesPerCode: e.DODDY_INVITE_DEVICES_PER_CODE,
    },
    claude: claudeKey !== "" ? { apiKey: claudeKey, model: e.DODDY_CLAUDE_MODEL, researchModel: e.DODDY_RESEARCH_MODEL } : null,
    chatClaude: claudeKey !== "" ? { apiKey: claudeKey, model: e.DODDY_CHAT_MODEL } : null,
    supabaseUrl,
    supabaseProjectUrl: supabaseOrigin,
    supabaseSecretKey: secretKey || null,
    ownerAccounts,
    composio,
    toolkits,
    monid,
    flights,
    allegro,
    payments,
    web,
    trustProxy: e.DODDY_TRUST_PROXY === "1",
    limits: {
      userDailyReads: e.DODDY_LIMIT_USER_DAILY_READS,
      userDailyToolRuns: e.DODDY_LIMIT_USER_DAILY_TOOL_RUNS,
      userDailyWebSearches: e.DODDY_LIMIT_USER_DAILY_WEB_SEARCHES,
      serviceDailyWebSearches: e.DODDY_LIMIT_SERVICE_DAILY_WEB_SEARCHES,
      userDailyClaude: e.DODDY_LIMIT_USER_DAILY_CLAUDE,
      serviceDailyClaude: e.DODDY_LIMIT_SERVICE_DAILY_CLAUDE,
      documentClaudeUnits: e.DODDY_DOCUMENT_CLAUDE_UNITS,
      userDailyResearch: e.DODDY_LIMIT_USER_DAILY_RESEARCH,
      userDocumentJobs: e.DODDY_LIMIT_USER_DOCUMENT_JOBS,
      serviceDocumentJobs: e.DODDY_LIMIT_SERVICE_DOCUMENT_JOBS,
      userDailyAsk: e.DODDY_LIMIT_USER_DAILY_ASK,
      serviceDailyAsk: e.DODDY_LIMIT_SERVICE_DAILY_ASK,
      serviceDailyGuestAsk: e.DODDY_LIMIT_SERVICE_DAILY_GUEST_ASK,
      serviceDailyWebChat: e.DODDY_LIMIT_SERVICE_DAILY_WEB_CHAT,
      serviceDailyCalls: e.DODDY_LIMIT_SERVICE_DAILY_CALLS,
      serviceMonthlyCalls: e.DODDY_LIMIT_SERVICE_MONTHLY_CALLS,
      userConcurrency: e.DODDY_LIMIT_USER_CONCURRENCY,
      serviceConcurrency: e.DODDY_LIMIT_SERVICE_CONCURRENCY,
      providerTimeoutMs: e.DODDY_PROVIDER_TIMEOUT_MS,
      maxPages: e.DODDY_MAX_PAGES,
      pageSize: e.DODDY_PAGE_SIZE,
      maxEvents: e.DODDY_MAX_EVENTS,
      attemptTtlSeconds: e.DODDY_ATTEMPT_TTL_SECONDS,
      // 24 KB (was 8): Claude's request plus up to 6,000 characters of material (ADR-564), which in
      // Polish can take two bytes a character.
      maxBodyBytes: 24 * 1024,
    },
  };
}

const HOSTNAME = /^(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$/;

/**
 * Payments are strictly opt-in: wallet "none" (the default) leaves every payment route unavailable.
 * Mock mode never reads live wallet settings. Messages name variables, never values.
 */
function loadPayments(e: z.infer<typeof EnvSchema>, problems: string[]): PaymentsSettings {
  const amount = (name: string, value: string, min = 10_000): number => {
    const parsed = parseUsdc(value);
    if (parsed === null || parsed < min || parsed > 10_000 * 1_000_000) {
      problems.push(`${name} must be an amount of USDC between 0.01 and 10000, like 0.25`);
      return 0;
    }
    return parsed;
  };
  const maxPerPayment = amount("DODDY_PAYMENTS_MAX_PER_PAYMENT_USDC", e.DODDY_PAYMENTS_MAX_PER_PAYMENT_USDC);
  const confirmAmount = amount("DODDY_PAYMENTS_CONFIRM_AMOUNT_USDC", e.DODDY_PAYMENTS_CONFIRM_AMOUNT_USDC);
  const userDaily = amount("DODDY_PAYMENTS_USER_DAILY_USDC", e.DODDY_PAYMENTS_USER_DAILY_USDC);
  const serviceDaily = amount("DODDY_PAYMENTS_SERVICE_DAILY_USDC", e.DODDY_PAYMENTS_SERVICE_DAILY_USDC);
  if (maxPerPayment > userDaily && userDaily > 0) problems.push("DODDY_PAYMENTS_MAX_PER_PAYMENT_USDC must not exceed DODDY_PAYMENTS_USER_DAILY_USDC");
  if (userDaily > serviceDaily && serviceDaily > 0) problems.push("DODDY_PAYMENTS_USER_DAILY_USDC must not exceed DODDY_PAYMENTS_SERVICE_DAILY_USDC");

  // Real money is NOT approved (ADR-737; the owner approved review of this code, not use). Only the test
  // network is accepted until the owner decides on mainnet; lifting this is a code change with its own ADR.
  if (NETWORKS[e.DODDY_PAYMENTS_NETWORK].testnet !== true) {
    problems.push("DODDY_PAYMENTS_NETWORK must be base-sepolia: paying on a network with real money is not approved (ADR-737)");
  }

  const hosts = (value: string) => value.split(",").map((h) => h.trim().toLowerCase()).filter((h) => h !== "");
  const allowedHosts = hosts(e.DODDY_PAYMENTS_ALLOWED_HOSTS);
  if (allowedHosts.some((h) => !HOSTNAME.test(h))) problems.push("DODDY_PAYMENTS_ALLOWED_HOSTS must be comma-separated host names like example.com");
  // A model chooses the page; with a real wallet it may only be one of the sites the owner listed.
  if (e.DODDY_MODE === "live" && e.DODDY_PAYMENTS_WALLET !== "none" && allowedHosts.length === 0) {
    problems.push("DODDY_PAYMENTS_ALLOWED_HOSTS must list the sites Doddy may pay when DODDY_MODE=live and DODDY_PAYMENTS_WALLET is set");
  }
  const queryHosts = hosts(e.DODDY_PAYMENTS_QUERY_HOSTS);
  if (queryHosts.some((h) => !HOSTNAME.test(h))) problems.push("DODDY_PAYMENTS_QUERY_HOSTS must be comma-separated host names like example.com");

  let cdp: CdpSettings | null = null;
  const names = ["CDP_API_KEY_ID", "CDP_API_KEY_SECRET", "CDP_WALLET_SECRET", "CDP_PAYMENT_ACCOUNT_ADDRESS"] as const;
  if (e.DODDY_MODE === "live" && e.DODDY_PAYMENTS_WALLET === "coinbase_cdp") {
    const missing = names.filter((n) => (e[n] ?? "").trim() === "");
    for (const n of missing) problems.push(`${n} is required when DODDY_PAYMENTS_WALLET=coinbase_cdp`);
    if (missing.length === 0) {
      const candidate: CdpSettings = {
        apiKeyId: e.CDP_API_KEY_ID!.trim(),
        apiKeySecret: e.CDP_API_KEY_SECRET!.trim(),
        walletSecret: e.CDP_WALLET_SECRET!.trim(),
        accountAddress: e.CDP_PAYMENT_ACCOUNT_ADDRESS!.trim(),
      };
      try {
        loadCdpKeys(candidate);
        cdp = candidate;
      } catch (error) {
        problems.push(error instanceof CdpKeyError ? error.message : "the Coinbase wallet settings are invalid");
      }
    }
  }
  return {
    wallet: e.DODDY_PAYMENTS_WALLET,
    network: e.DODDY_PAYMENTS_NETWORK,
    maxPerPayment,
    confirmAmount,
    userDaily,
    serviceDaily,
    allowedHosts,
    queryHosts,
    cdp,
  };
}

/** Defaults used by tests; never read from the environment. */
export function testLimits(overrides: Partial<Limits> = {}): Limits {
  return {
    userDailyReads: 30,
    userDailyToolRuns: 100,
    userDailyWebSearches: 30,
    serviceDailyWebSearches: 200,
    userDailyClaude: 40,
    serviceDailyClaude: 100,
    documentClaudeUnits: 5,
    userDailyResearch: 40,
    userDocumentJobs: 1,
    serviceDocumentJobs: 3,
    userDailyAsk: 50,
    serviceDailyAsk: 500,
    serviceDailyGuestAsk: 100,
    serviceDailyWebChat: 200,
    serviceDailyCalls: 300,
    serviceMonthlyCalls: 3_000,
    userConcurrency: 1,
    serviceConcurrency: 4,
    providerTimeoutMs: 2_000,
    maxPages: 3,
    pageSize: 50,
    maxEvents: 100,
    attemptTtlSeconds: 600,
    maxBodyBytes: 8 * 1024,
    ...overrides,
  };
}
