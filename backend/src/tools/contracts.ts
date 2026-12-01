import { z } from "zod";
import { ConnectionReason, Mode, ReceiptStatus } from "../contracts.js";
import { TOOLKIT_IDS } from "./catalog.js";
import { CLAUDE_SECTION_ID } from "./claude.js";
import { WEB_SECTION_ID } from "./websearch.js";

/**
 * Doddy-owned HTTP contract for online-account tools (v1). Request bodies are strict: a user ID,
 * a connection ID, a Composio slug or any unknown field is rejected, not ignored.
 */

export const ToolkitIdSchema = z.enum(TOOLKIT_IDS as [string, ...string[]]);

/** A Settings section: a Composio account, web search (Monid) or Claude (ADR-564); the last two need no account. */
/** Flights: Kiwi.com search and Duffel booking, no account (decision 2026-11-11-flights-kiwi-search-duffel-booking). */
export const FLIGHTS_SECTION_ID = "flights";
export const SectionIdSchema = z.enum([WEB_SECTION_ID, CLAUDE_SECTION_ID, FLIGHTS_SECTION_ID, ...TOOLKIT_IDS] as [string, ...string[]]);
export const ToolStatus = z.enum(["unavailable", "disconnected", "connecting", "connected", "permission_insufficient", "expired", "error"]);

export const ToolViewSchema = z
  .object({
    name: z.string(),
    title: z.string(),
    blurb: z.string(),
    risk: z.enum(["read", "write"]),
    /** True only if the user switched it on and the account is connected with an acceptable grant. */
    enabled: z.boolean(),
  })
  .strict();

export const ToolkitViewSchema = z
  .object({
    id: SectionIdSchema,
    title: z.string(),
    access: z.string(),
    /** False for web search: there is nothing to connect, only the tool switch. */
    needsAccount: z.boolean(),
    status: ToolStatus,
    reason: ConnectionReason.nullable(),
    connectedAt: z.string().nullable(),
    remoteCleanup: z.enum(["none", "pending", "failed"]),
    tools: z.array(ToolViewSchema),
  })
  .strict();
export type ToolkitView = z.infer<typeof ToolkitViewSchema>;

export const ToolsCatalogSchema = z.object({ mode: Mode, toolkits: z.array(ToolkitViewSchema) }).strict();
export type ToolsCatalog = z.infer<typeof ToolsCatalogSchema>;

export const ToolReceiptSchema = z
  .object({
    operationId: z.string().uuid(),
    operation: z.enum(["connect", "disconnect", "switch", "read", "write"]),
    toolkit: SectionIdSchema,
    tool: z.string().nullable(),
    timestamp: z.string(),
    mode: Mode,
    status: ReceiptStatus,
    summary: z.string().max(200),
    errorCode: z.string().nullable(),
    providerReference: z.string().nullable(),
  })
  .strict();
export type ToolReceipt = z.infer<typeof ToolReceiptSchema>;

export const ToolkitResultSchema = z.object({ toolkit: ToolkitViewSchema, receipt: ToolReceiptSchema }).strict();
export type ToolkitResult = z.infer<typeof ToolkitResultSchema>;

export const SwitchRequestSchema = z.object({ tool: z.string().min(1).max(64), enabled: z.boolean() }).strict();

export const PrepareRequestSchema = z
  .object({
    tool: z.string().min(1).max(64),
    arguments: z.record(z.unknown()),
    /** IANA zone; needed by tools that find an item by its local time (calendar events). */
    timeZone: z.string().min(1).max(64).optional(),
  })
  .strict();

export const RunRequestSchema = z
  .object({
    tool: z.string().min(1).max(64),
    arguments: z.record(z.unknown()),
    /** IANA zone used to show times; offsets and abbreviations are refused. */
    timeZone: z.string().min(1).max(64),
    approvalId: z.string().uuid().optional(),
  })
  .strict();

export const PrepareResultSchema = z
  .object({
    mode: Mode,
    tool: z.string(),
    preview: z.object({ title: z.string(), lines: z.array(z.string()), confirmLabel: z.string() }).strict(),
    approvalId: z.string().uuid(),
    expiresAt: z.string(),
    /**
     * ADR-322: the same write (same arguments) already ran in the last day. `succeeded`: it went
     * through. `outcome_unknown`: it may have. `found`: it may have, and a look found it there.
     */
    earlier: z.object({ status: z.enum(["succeeded", "outcome_unknown", "found"]), at: z.string() }).strict().optional(),
  })
  .strict();
export type PrepareResult = z.infer<typeof PrepareResultSchema>;

/**
 * One listed email or task, for screens such as the morning brief (ADR-231). Metadata only:
 * never an email preview or body, never task notes.
 */
export const ResultItemSchema = z
  .object({
    kind: z.enum(["email", "task"]),
    /** Email subject or task text. */
    title: z.string(),
    /** Email sender as Gmail gives it (Outlook: "Name <address>"); null for tasks. */
    from: z.string().nullable(),
    /** Email received time or task due, in the user's time zone, as text; null when unknown. */
    when: z.string().nullable(),
    /** Todoist priority 1; always false for email. */
    urgent: z.boolean(),
  })
  .strict();
export type ResultItem = z.infer<typeof ResultItemSchema>;

export const RunResultSchema = z
  .object({
    mode: Mode,
    tool: z.string(),
    /** Written for the voice agent: states only what the provider returned. */
    text: z.string(),
    count: z.number().int().min(0),
    truncated: z.boolean(),
    callDestinations: z.array(z.object({ name: z.string().min(1).max(120), phone: z.string().min(1).max(32) }).strict()).max(5).optional(),
    /** find_places only: the places in `text`, as data for the app (its merge with Apple Maps near the user). */
    places: z.array(z.object({
      name: z.string().min(1).max(120),
      address: z.string().max(160).optional(),
      rating: z.number().min(0).max(5).optional(),
      reviews: z.number().int().min(0).optional(),
      phone: z.string().min(1).max(32).optional(),
      hoursToday: z.string().max(120).optional(),
      openNow: z.boolean().optional(),
      latitude: z.number().min(-90).max(90).optional(),
      longitude: z.number().min(-180).max(180).optional(),
    }).strict()).max(5).optional(),
    /** check_email, check_outlook_email and list_todoist_tasks only: the same items as `text`, without previews. */
    items: z.array(ResultItemSchema).optional(),
    /** Writes: the provider's id for the draft or task (ADR-322). */
    externalId: z.string().optional(),
    /** True when this answers a repeated run of an approval that already succeeded: nothing ran again. */
    replayed: z.boolean().optional(),
    /**
     * make_document (ADR-564): the file Claude is making. `url` is a private link for the app to
     * show as a button, never for the voice agent; it shows "still making" until the file is ready.
     */
    document: z
      .object({ url: z.string().url(), name: z.string(), kind: z.string(), status: z.enum(["working", "ready", "failed"]) })
      .strict()
      .optional(),
    /**
     * find_flights: Kiwi.com's page for each flight shown, for buttons in the app. plan_trip: each option's
     * Kiwi.com page, then its Booking.com and Airbnb searches (and wakacje.pl for a package), at most 12
     * (flights/planTrip.ts). Never for the voice agent, which is told the flights without their links.
     */
    links: z.array(z.object({ title: z.string().max(160), url: z.string().url() }).strict()).max(12).optional(),
    receipt: ToolReceiptSchema,
  })
  .strict();
export type RunResult = z.infer<typeof RunResultSchema>;

export const ToolReceiptsSchema = z.object({ receipts: z.array(ToolReceiptSchema) }).strict();
