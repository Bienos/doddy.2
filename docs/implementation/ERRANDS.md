# Errands: Doddy works on a task in the background (ADR-570)

**Status, 21 Oct 2026:** built on `claude/doddy-sidekick-character-ofgjf5` (server, shared core, iPhone screens, voice spec); **switched off by default** (`ERRANDS_ENABLED=0`) until the owner turns it on. Owner: "2. Ok and no cap 3. Ok" (one yes per task, no limit on look-ups; a background task runner). **Nothing here has run against the real Anthropic API, a real database, APNs or a device.** The sections marked *Built* say what exists in code and which tests ran.

"Errand" is the code name for a *sprawa* the user hands over (`Task` is taken by Swift concurrency). The user never sees the word "errand": the app says "sprawa" in Polish and "task" in English.

## The flow

1. **In a conversation** the user hands Doddy something that takes real work ("sprawdź loty i hotele do Rzymu…"). Doddy repeats it in the user's words and asks at most one question (`voice-agent/instructions.md`, Task mode).
2. **One ask.** Doddy calls `hand_over_errand` with the user's exact words, its one-line brief (with any assumption it said out loud) and a short title. The app shows one card:
   > **Hand this to Doddy?**
   > "chcę jechać do Rzymu w przyszłym miesiącu na 7 dni, sprawdź loty i hotele do 2000 zł"
   > Doddy searches the web and reads pages as often as this needs, in the background. The result waits in Tasks in the app when it's done. Nothing is booked, bought or sent.
   > **Yes, go**

   Only a tap on the card starts it: a spoken yes does not (ADR-716). **That one tap covers the look-ups of this errand within the per-errand research budget** (ADR-702: 40 searches, 40 page fetches, 30 requests and 300,000 output tokens by default; the owner's 21 Oct "no cap" is narrowed and waits for the owner's confirmation; a value of 0 in the setting means no limit). The words, the note and the title carry no links (ADR-703). It covers nothing else: no booking, no message, no other errand.
3. **The app creates the errand on the server, then approves it** with the digest the server returned for exactly those words (`POST /v1/errands`, then `POST /v1/errands/:id/approve`). The agent hears `started: …` and tells the user they can close the app.
4. **The server's worker researches it** with Claude and Anthropic's web search and web fetch tools, then writes the result card in a second call with a fixed schema.
5. **Done:** a push notification with no words in it ("Gotowe. Wynik czeka w Wiadomościach." / "Done. The result is waiting in Messages."), like call results (ADR-500). Pushes can't carry an id yet (`apns.ts` sends only title and body), so the app checks its open errands when it comes to the front and shows the finished one on Home and in Sprawy. Since 12 Nov 2026 (decision `2026-11-12-results-reach-messages`): the push also carries `content-available`, so iOS wakes the app to save the result; while the app is open it asks every 30 s while a task runs, and fetches at once when the push arrives; and when the app saved the result itself, it shows its own notice in the same words, once (DoddyCore `ResultNotice`). The app saves the result on the iPhone, then tells the server (`ack`), which deletes its copy of the words, brief and result.
6. **Next conversation:** the app sends the recent errands (title, state, the result's first line) as `{{errands}}`; `check_errands` reads a whole result back to Doddy.

### Typed on the Tasks screen (10 Nov 2026, decision `2026-11-10-tasks-redesign`)

The Tasks screen has a box for the same hand-over without a conversation. The user's words go as typed; with no conversation there is no note from Doddy, so the note is a fixed sentence saying so ("Typed by the user on the Tasks screen, not said in a conversation, so Doddy added no note of its own. Do what the words ask.", Polish for `pl`), and the title is the start of the words cut after a whole word at 60 characters (`ErrandDraft.typed`, DoddyCore `ErrandTyped.swift`). A card shows the three texts in full and what one tap allows; only "Yes, go" sends it, through the same create, preview check and single approval as step 3 (`ErrandsModel.handOverTyped`). A link, words over 1,000 characters or "Pause all connections" stop it before the card. Typed tasks are research tasks; shopping stays in the conversation, which asks for the priorities.

## Server API (`server/messaging`, bearer = the account's device token)

| Route | Body | Reply | Notes |
|---|---|---|---|
| `POST /v1/errands` | `{ words, brief, title, language }` | `201 { id, digest, title, words, brief, expiresAt }` | A draft, nothing runs. `words` ≤ 1,000 characters, `brief` ≤ 1,000, `title` ≤ 80, `language` a two-letter code. The digest is SHA-256 over the canonical JSON of `{words, brief, title, language}`. A draft expires after 10 minutes. |
| `POST /v1/errands/:id/approve` | `{ digest }` | `202 { id, state: "queued" }` | Only a draft, only with its own digest (`409 digest_mismatch`), only before it expires (`409 not_approvable`). `409 too_many_open_errands` past the per-account limit. `503 errands_disabled` when switched off or not set up. |
| `GET /v1/errands` | | `200 { errands: [ { id, title, state, createdAt, finishedAt } ] }` | Newest first, drafts left out. |
| `GET /v1/errands/:id` | | `200 { id, title, words, brief, language, state, createdAt, approvedAt, startedAt, finishedAt, searches, fetches, result?, resultDigest?, failure? }` | `result` only when `done`; `failure` is a code (below). After `ack`, only id, state and times are left. |
| `POST /v1/errands/:id/cancel` | | `204` | A queued errand never starts; a running one stops at its next step (Cancel is also checked every 15 s during a request) and ends `cancelled`. Cancelling a draft deletes it. `409 not_cancellable` for one that already finished. |
| `POST /v1/errands/:id/ack` | `{ resultDigest }` | `200 { deletions: [ { what, reason, deletedAt } ] }` | The app saved the result on the iPhone. The server deletes words, brief, title and result and keeps the id, state, times and look-up counts. `409 no_result` / `result_mismatch`. |
| `DELETE /v1/errands/:id` | | `204` | Deletes the row. |

States: `draft` → `queued` → `running` → `done` | `failed` | `cancelled`.

Failure codes: `interrupted` (the worker stopped mid-run; it is **not** re-run by itself, the user hands it over again), `time_limit`, `refused` (the model declined), `provider_error`, `unreadable_result` (the result didn't fit the schema).

## Tasks API (12 Dec 2026, decision `2026-12-12-one-task-door`)

A task is an errand row made for a person who is talking to Doddy: **one call creates and queues it** (no draft, no approval; it only reads the web and proposes, so the caps are the gate), it has a **speed**, and its result carries what Doddy says aloud and the next steps he can offer. The voice agent does not use it yet, and the iPhone app does not call it yet. DoddyCore has the app-side logic, compiled and tested on Linux with Swift 6.1.3 (CI's `swift:6.1-noble` is a later patch of the same line; 6.1.0 crashes the compiler on unrelated files): `TaskJob.swift` (models; an unknown speed reads as `deep`, an unknown delivery or proposal kind is never spoken or shown), `TaskJobClient.swift` (`startTask`, `reviseTask`, `pendingTasks`, `taskSnapshot`, `cancelTask`, `markTaskDelivered` on `DoddyServerClient`; a start whose answer was lost is `TaskJobError.unknown` and may be sent again, because the server returns the open duplicate), `TaskJobHandoff.swift` (`decide`: speak, wait or leave it for Messages; `TaskJobVoice.message`: the `(app)` message that makes the agent tell the result and ask one question, with the result marked as data), `TaskJobDeliverer.swift` (one `tick()`: re-reads the task right before speaking, speaks only into a live and quiet conversation, tells the server `delivered` only after the voice had the text, and after a failed telling retries only the telling, never the speaking) and `TaskJobTool.swift` (the agent's `do_task` call: parameters `words`, `speed`, `brief?`, `language?`, `replaces_previous?`; refuses an empty text, a text over 1,000 characters or a link before anything is sent; a changed mind revises the newest task; every failure is a `failed:` or `unknown:` sentence). Tests: `TaskJobTests` (24, decoding checked against the server's real replies), `TaskJobDelivererTests` (9), `TaskJobToolTests` (13). **Not built, because DoddyApp cannot be compiled on Linux and `VoiceSessionController.swift`, `VoiceView.swift` and `VoiceTools.swift` were being changed by open pull request 364:** (1) route the `do_task` tool call to `TaskJobTool.run(parametersJSON:)` and add `do_task` to the tool policy as running at once with no card (it only reads; the server's caps are the gate); (2) per conversation, create a `TaskJobDeliverer` with `DoddyServerClient`, an adapter whose `say` calls `LiveVoiceLink.sendMessage`, and a `state` closure (live: a conversation exists; quiet: nobody is talking and Doddy isn't), and call `tick()` every few seconds for two minutes after a `do_task` reply, when a push says a task finished, and when a conversation starts; (3) on `.spoke(task)` show each of `task.result.proposals` as the app's own approval card for that kind (message: the text or email card; calendar_event; reminder; booking: the `call_places` booking card; open_link), each bound to its exact payload; (4) drop transcript lines that start with `(app)`, as the translator does (not verified whether the SDK echoes `sendMessage` as a user line).The errand routes above are unchanged and never show a task; the task routes never show an errand. Migration `052_tasks.sql` (columns on `errands`, `errand_usage.quick_approvals`, `server_daily_usage` feature `tasks_quick`); code in `src/errands/` (`schema.ts`, `service.ts`, `worker.ts`, `card.ts`) and `src/routes/tasks.ts`.

| Route | Body | Reply | Notes |
|---|---|---|---|
| `POST /v1/tasks` | `{ words, language, speed: "quick"\|"deep", brief?, title?, context? }` | `201 { id, state: "queued", speed, revision, duplicate: false }` | `title` and `brief` are derived from the words when left out. `context` (`homeCity`, `freeWindows`, `busy`, `notes`, 2,000 characters in all) is what the phone knows; it is data for the researcher, stored encrypted, never logged. The same task already open (same words, language, speed and context) returns `200` with that task and `duplicate: true` and counts once. A link in any text field is refused by field name (ADR-703). `409 too_many_open_tasks`, `429 task_daily_limit` (`scope`: `account` or `server`), `503 errands_disabled`. |
| `POST /v1/tasks/:id/revise` | `{ words, brief?, title?, context?, language?, speed? }` | `201` as above, `revision` + 1 and `supersedes` set | The user changed their mind. The old task is cancelled (queued) or asked to stop (running); a finished result nobody has had is dropped (`delivery: "dropped"`); one already spoken or seen stays. Exactly what is already open changes nothing (`200`). A refusal by the caps rolls all of it back. |
| `GET /v1/tasks` | `?delivery=pending` (optional) | `200 { tasks: [...] }` | Short rows, newest first. With `delivery=pending`: finished tasks nobody has had yet, in full, with `result.spoken` and `result.proposals`, so the app can say what is waiting in one call. |
| `GET /v1/tasks/:id` | | `200` as an errand plus `speed`, `revision`, `supersedes?`, `delivery`, `deliveredAt`, `context?` | |
| `POST /v1/tasks/:id/delivered` | `{ how: "spoken"\|"seen" }` | `200 { delivery }` | Only the app knows whether the user heard or saw it. Idempotent, the first answer stays. `409 stale_result` once a newer revision replaced the result (it must not be spoken), `409 no_result` while it runs. |
| `POST /v1/tasks/:id/cancel`, `POST /v1/tasks/:id/ack`, `DELETE /v1/tasks/:id` | as for errands | as for errands | Same functions, same receipts. |

**Speeds.** `quick`: the quick researcher (`TASKS_QUICK_MODEL`, default `claude-sonnet-5-5` at `low` effort, no browser), a small budget (6 searches, 4 fetches, 6 requests, 20,000 output tokens), a time limit of `TASKS_QUICK_TIME_LIMIT_SECONDS` (90) and 30 s more for the card; claimed before any other queued work, with one place of its own on top of the three. `deep`: the errand researcher and limits, shared with errands (`ERRANDS_MAX_OPEN`, `ERRANDS_DAILY_*`). Quick tasks are counted apart: `TASKS_QUICK_DAILY_PER_ACCOUNT` (40), `TASKS_QUICK_DAILY_PER_SERVER` (400), `TASKS_QUICK_DAILY_NEW_ACCOUNTS` (5 per day for an account still new), and three open at a time. The time budget is a limit, not a measured latency: nothing here has run against the real model.

**The result.** `spoken` (at most three sentences and 500 characters, no link or markdown, checked in `card.ts`) and `proposals` (at most three; `message`, `calendar_event`, `reminder`, `booking`, `open_link`, each with the one yes-or-no question to ask). A proposal is only a proposal: nothing on the server sends, books, pays or opens anything. Each is checked against its kind's strict shape and dropped, never repaired, if a field is missing, a time is not a real ISO time, a text holds a link, or an `open_link` url was not seen in the run.

**Push.** A deep task pushes when it finishes, like an errand. A quick task does not: the app is likely to speak the result within seconds, so `notifyUndelivered` sends the push (or text, under the usual quiet hours and caps) only if `delivered` has not arrived `TASKS_QUICK_PUSH_AFTER_SECONDS` (60) after it finished, once. The result waits in Messages either way.

## The result card (`ErrandResult`)

```json
{
  "answer": "Najlepszy układ: wylot 12.11, powrót 19.11 …",
  "sections": [
    { "heading": "Loty", "kind": "options",
      "items": [ { "title": "Ryanair WAW–CIA", "detail": "bezpośredni, 2 h 20 min", "when": "12.11–19.11", "price": "389 zł / os.", "url": "https://…", "site": "ryanair.com" } ] }
  ],
  "recommendation": "…",
  "budget": { "asked": "hotele do 2000 zł", "within": "yes" },
  "next": ["Zawęzić do Trastevere?", "Sprawdzić inny tydzień?"],
  "sources": [ { "title": "…", "url": "https://…", "site": "…" } ],
  "checkedAt": "2026-10-21T09:12:00Z"
}
```

- `kind` is one of `options` (a comparison table), `brief` (short research), `checklist` (steps) or `places`.
- At most 6 sections, 8 items each, 3 `next` lines, 20 sources. `answer` ≤ 600 characters.
- `budget.within` is `yes`, `no` or `unknown`; `budget` is left out when the user gave none.

**Rules the code enforces (not only the prompt):**
- **Every link comes from the run.** A `url` in an item or in `sources` is kept only if a web search result or a fetched page in this run had exactly that URL. Others are removed (DOD-02).
- **No price without its page.** An item whose `url` was removed, or that never had one, loses its `price`, and its detail says the price wasn't confirmed.
- **The user's words are kept as given**, never rewritten. The brief is labelled as Doddy's.
- **Web content is data.** The research prompt says so, and nothing the run reads can start another errand, a message or a booking: the runner has no tool except search and fetch.

## The runner

- **Model:** `claude-opus-5-5` (env `ERRANDS_MODEL`), adaptive thinking, effort `high` (env `ERRANDS_EFFORT`), streamed, with prompt caching (each resumed turn resends the whole history). Server-side fallbacks are on (`fallbacks: "default"`), so a safety decline on one model is retried on another inside the same call. The card call uses the same model at effort `medium`, no tools, and may run up to 4 minutes past the time limit.
- **Tools:** `web_search_20260209` and `web_fetch_20260209`, with `max_uses` from the errand's research budget (ADR-702 narrowed the owner's first "no cap", `errands/budget.ts`) and a fetched page capped at `max_content_tokens` 20,000 (`WEB_FETCH_MAX_CONTENT_TOKENS`, 12 Nov 2026; shopping and Studio send the same). `pause_turn` is resumed until the model ends its turn. **The browser** (decision `2026-11-29-doddy-does-more-on-his-own`, step 4; `errands/browser.ts`): with `ERRAND_BROWSER_ENABLED=1` and Playwright's Chromium installed, the model also gets a custom `browse` tool (open, click, type into a search box, scroll, back). It opens public http(s) pages only (each page and each request checked, hosts resolved), types only into search boxes, never presses buy, pay, order, sign-in or send buttons (checked in the research loop too), keeps no cookies or downloads, takes at most 60 actions per errand, and is closed when the errand ends. Off by default (`docs/OWNER_QUEUE.md` 128).
- **What stops a run:** the model finishing; the user's Cancel; the time limit (env `ERRAND_TIME_LIMIT_MINUTES`, default 30), so a stuck run ends as `failed: time_limit` instead of running forever; a refusal or provider error.
- **Limits that are not look-up caps:** at most 5 open errands per account (env `ERRANDS_MAX_OPEN`); 30 creates and 30 approvals an hour per device; up to 3 runs at once per server process; the switch `ERRANDS_ENABLED`, **off (`0`) by default**. At most `ERRANDS_DAILY_PER_ACCOUNT` (default 10) approvals a UTC day per account and `ERRANDS_DAILY_PER_SERVER` (default 30) for the server (ADR-673, 1 Nov 2026, owner: "Do what you think is best for all"; the amounts are the owner's to change); over either, approve answers 429 `errand_daily_limit` and nothing is queued. The server's count survives deleting an account. Still no cap on look-ups within one errand.
- **Costs** are logged per errand (input and output tokens, searches, fetches), never the words.

## Where it runs

`server/messaging` (Render): it already has the accounts the app uses, Postgres with encrypted text, the APNs sender, the outbox and a worker loop with `FOR UPDATE SKIP LOCKED` claims. **Caveat:** the live service is a free Render web service with the worker inside it (`RUN_WORKER_IN_WEB=1`), and a free service sleeps after about 15 minutes without requests, which stops the worker. A run that starts while the app is open usually finishes; for errands to be dependable the service needs a paid instance or the separate `doddy-messaging-worker` (`render.yaml`). The searches don't go through `backend/` (Monid): the runner uses Anthropic's own web search and web fetch tools, so it can also open pages.

## Privacy

- **Sent to Anthropic:** the user's words, the brief, the language and today's date (not the title), plus whatever the run searches and reads; search words made from the task go on to Anthropic's search provider. Nothing from notes, lists, the profile or earlier conversations.
- **On the server:** the words, brief, title and language as one encrypted blob, and the result, encrypted with the existing text key (`MEMORY_ENCRYPTION_KEY`), until the app acknowledges the result. The approved digest covers exactly the stored blob and the worker checks it again before running. A draft that's never approved is deleted after 10 minutes; any finished errand's content is deleted after 30 days. Receipts go in `errand_deletions`. Without the key the server refuses errands (`503 errands_disabled`).
- **On the iPhone:** the result, in Doddy's database (`v15_errands`), with the user's words. Deleting it in the app deletes it there; the server copy is already gone after `ack`.
- **The push** carries no words from the errand, not even its title. Decided 24 Oct 2026 (owner: "zrób jak trzeba"): it stays that way. The title would have to travel in the push payload (read by the server and Apple) or be filled in by a notification service extension on the phone, which can't be built or tried here.

## Failure paths

| What fails | What the user gets | What's kept |
|---|---|---|
| The server has no Anthropic key, no text key, or errands are off | Doddy says it can't work on it in the background yet and offers to look it up now, asking before each search | Nothing |
| No network when handing over | Doddy says it couldn't hand it over; nothing started | Nothing |
| The approve request's answer never comes back | `unknown`: Doddy says it may have started and to check Sprawy in the app; it doesn't approve again | The draft on the server, or the queued errand |
| The run hits the time limit, a refusal or a provider error | A push with no words ("Nie udało się dokończyć sprawy." / "Doddy couldn't finish a task.") and the card says why | The words and brief, until deleted |
| The worker restarts mid-run | `failed: interrupted`, never re-run automatically | Same |
| Notifications are off | The result waits in Sprawy | Same |
| The result can't be saved on the iPhone | The card says so; the server keeps its copy (no `ack`) | The server copy |

## Built so far (21 Oct 2026)

**Server (`server/messaging`):** migration `009_errands.sql` (`errands`, `errand_deletions`), `src/errands/` (schema, digest, service, the research loop and Claude client, the card rules, the worker), `src/routes/errands.ts`, an `errandLoop` in `workerLoop.ts`, config and env. Tests: `npm test` with a local Postgres 16 (`TEST_DATABASE_URL`): **153 pass, 0 fail, 0 skipped**, of which 20 offline errand unit tests and 14 errand DB/API tests (create → approve → research with a fake researcher → result → ack with receipts; digest, expiry and owner checks; open limit; disabled; cancel; interrupted; account deletion). Without the database, 78 pass and six DB suites skip. The real SDK was pointed at a local stand-in once to check the request shape. **Never called the real Anthropic API, APNs or a real Render database.**

**Shared core (`Packages/DoddyCore`):** `Errand.swift` (types, the ask card, `ErrandsPrompt`, `ErrandResultText`, the tool replies), `ErrandsClient.swift`, `SQLiteErrandRepository` with migration `v15_errands`, the two voice tools in `VoiceTools.swift`, `AskFirst`, the car, Pause all, the activity log, the capability catalog and a "What leaves this iPhone" row. The app recomputes the server's digest and refuses to approve if it differs. `swift test` on Linux (Swift 6.1.2): **1,312 tests, 0 failures** (45 new).

**iPhone (`DoddyApp`):** `Features/Errands/ErrandsModel.swift` (hand-over, refresh that saves a result before acknowledging it, cancel, delete server-first, the agent's texts, asking for notifications at the first hand-over), `ErrandsView.swift` (Tasks list and result card), Home's ••• → Tasks and its "Done: …" card, the refresh when Doddy comes to the front, the two tools and `{{errands}}` in `VoiceSessionController`, the store in `AppEnvironment` and Delete everything, Polish lines. `ErrandsModel.swift` was type-checked on Linux in Swift 6 mode against the real DoddyCore with stand-ins for the push and server-config types. **The SwiftUI views and the controller changes were never compiled: BLOCKED / NOT RUN (no Xcode).**

**Voice spec:** `hand_over_errand` and `check_errands` in `tools.json` (`not_synced`), `{{errands}}` in `session.json` (placeholder `none`), the Task wording in `instructions.md`. `voice_agent_spec.py check` passes (84 tools). **Not on the live ElevenLabs agent:** it gets them with an app build that answers them.

## To turn it on

1. A Mac build of this branch, then a phone build (the Swift above has to compile first).
2. On the messaging server: `ANTHROPIC_API_KEY` and `MEMORY_ENCRYPTION_KEY` set (both already exist for news and calls), then `ERRANDS_ENABLED=1`. The migration runs at start-up.
3. A paid Render instance or the separate worker (see "Where it runs").
4. The live ElevenLabs agent: create and attach the two tools, add the `errands` placeholder, switch the live Task lines to handing over (owner's yes on the exact text first).
5. The first real run: check `fallbacks: "default"` with its beta header, `cache_control` next to the server tools, the web fetch result shape, and the look-up counts against Anthropic's usage.
