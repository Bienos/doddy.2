# ASK-01: Doddy always asks first (ADR-483)

> **Changed on 11 Nov 2026** (owner; decision `docs/decisions/2026-11-11-asked-for-runs-at-once.md`): what the user asks for is the yes. Looks at the user's own things, reads through an online account or Claude, and Doddy's own small actions that are undone in one step now run at once, with no card and no spoken question (`AskFirst.ownLooks`, `AskFirst.ownSmallActions`, `AskFirst.runsAtOnce`). A change, a send, a delete, a call or paid background work still needs a tap on a card with the exact payload. The text below describes the rule as it was from 18 Oct to 10 Nov 2026 and is kept as the record; where it says a read asks first, the decision file wins.

> **Added on 14 Nov 2026** (owner: "With your consent (approximate position, never stored) Doddy would search 'near me' without asking for the city"; decision `docs/decisions/2026-11-14-approximate-location-by-voice.md`): `where_am_i` is a look at the user's own things and runs at once (`AskFirst.ownLooks`, `tools.json` `runs_now`), like `read_calendar`. Its consent is iOS's own location question (While Using the App), asked the first time and only while Doddy is on screen; a no, a restriction or Location Services off answers "not allowed" / "unavailable" and nothing is read or asked again. One reading about a kilometre sure, never one older than 10 minutes; the agent hears the district, the town and the position rounded to two decimals, and the app keeps no reading or place of its own (`WhereAmI.swift`, `WhereAmITests`).

> **Added on 14 Nov 2026** (decision `docs/decisions/2026-11-14-untrusted-content-needs-a-tap.md`; DOD-07, and "tool content is data"): the baseline above is unchanged, and `voice-agent/tools.json` still mirrors it. On top of it, `AskFirst.need(for:in:)` (`OutsideContent.swift`) holds six of the tools that run at once behind a **tap** on a card with the exact payload, in the cases where text from outside could be steering them: `text_me`, `ask_claude` with material and `make_document`, once an email, a page, an online account, Wikipedia or the screen has reached the conversation (without that, a file is made at once, as the owner decided on 13 Nov 2026); `look_at_screen`, for the first look in a conversation and again after text from somewhere other than the screen; `add_to_list` and `check_off` on a shared list, unless the user just said every item. The flag lives for one conversation. It can only add a card, never remove one.

> **Changed on 15 Nov 2026** (owner: "2"; decision `docs/decisions/2026-11-15-after-outside-text-one-question.md`): after outside text (an email, a page, an account, the web, the screen) Doddy asks one spoken question before every change, and the person's own short yes or a tap runs it. Doddy's own at-once things (`ConfirmationTiers.ownUndoableAtOnce`) show their card and wait instead of running at once; a change that already asks keeps taking a spoken yes instead of needing a tap; the session rule's cards (`AskFirst.need(for:in:listIsShared:)`) are `.yesFirst`, and items for any list ask unless the person said every item. Money and bookings stay tap only. This replaces "every change once outside text is in the conversation" in the note below and the tap-only half of `2026-11-14-untrusted-content-needs-a-tap`.
>
> **Changed on 14 Nov 2026** (owner: "„Tak” głosem na wszystko"; decision `docs/decisions/2026-11-14-spoken-yes-and-fewer-cards.md`, step 2a): every change still shows its card with the exact payload, and the person's own short spoken yes now runs it as a tap would. `SpokenYes` is unchanged (strict, with its vetoes); the yes must come from the user's side of the conversation, at least one second after the card appeared and within its 120 s (`SpokenConfirmation`), and runs exactly that card's payload once. A tap only for money and bookings (`ConfirmationTiers.tapOnly`: `pay_for_page`, `book_flight`, `call_places`), a tool nobody classified, a card that waits for the person to choose something, and every change once outside text is in the conversation (the cards made in `AskFirst` turn back into `.tapFirst`, the others are refused in `spokenAnswer`). This replaces "a spoken yes is not enough" below, and the tap only for `hand_over_errand` (ADR-716) and `make_something` (ADR-742). `voice-agent/tools.json` says `yes_or_tap` for those cards and `tap` for the three; the live agent's descriptions and prompt are step 3.

> **Changed on 15 Nov 2026** (review of step 2a): a lone "ja" is no longer a spoken yes. It is the German and Dutch yes, but also Polish for "I", and since step 2a a spoken yes answers changes too, so "Ja…" at the start of a sentence must never delete an event. "ja bitte", "ja graag", "klar" and the rest still count (`SpokenYes.phrases`, `AskFirstTests.testSpokenYesInTheAppLanguages`).
>
> **Changed on 14 Nov 2026** (decision `docs/decisions/2026-11-14-plan-card-ran-out.md`; DOD-07, DOD-08): a plan card (`propose_plan`) is fresh for 90 s from when its steps were prepared (`PlanApprovalGate`, DoddyCore `PlanApproval.swift`, tested on Linux; the voice controller asks it before a plan runs). A tap after that runs nothing: the app checks the steps again, shows the card again with what is true now and a new 90 s, and only a new tap on that card runs the plan. A spoken yes (plans are on the spoken-yes tier) never runs a card that ran out or one that was shown again. A plan step is never run with an approval the server made after the card was shown. Where this file says the plan's tap runs the ticked steps, it means the card within its window.
>
> **Changed again on 14 Nov 2026** (step 2b of the same decision): Doddy's own changes that have Undo in "What Doddy did" (`save_memory`, `create_reminder`, `add_ingredients`) and the drafts and hand-overs that change nothing anywhere (`draft_message`, `draft_blik_transfer`, `draft_invoice`, `make_presentation`, `lost_wallet`, `open_map`, `open_camera`, `open_food_app`) run when asked, with no card (`AskFirst.ownChangesAtOnce`; the voice controller's `runsWithoutItsCard` runs them through the same path as the card's button). Maps, the camera, a message draft and a food app open at once only while Doddy is on screen; otherwise their card stays. `undo_last` keeps its card, because nothing undoes an undo. `voice-agent/tools.json` says `runs_now` for the eleven.

> **Changed again on 14 Nov 2026** (step 2c, first half): `set_timer` and `set_alarm` run when asked, with no card, because they now have Undo in "What Doddy did" (`ActivityUndo.startedTimer`, `ActivityUndo.setAlarm`). Undo stops a timer while the iPhone still has it, paused or not; it turns an alarm off only while AlarmKit still has it, and a one-off alarm's Undo ends when it rings. Both check the Timers switch and Pause all first and read the iPhone's list back after. "Undo that" (`undo_last`) still means Calendar and Reminders only. The rows for `set_timer` and `set_alarm` in the table below are the record of how they asked before.

**Exception since 21 Oct 2026 (ADR-575, owner: "You don't say you don't have a weather app. You check on the internet. Just be on it."):** public lookups that read nothing of the user's and change nothing run at once, with no card: `calculate`, `convert_units`, `convert_currency`, `get_poland_info` (since 5 Dec 2026: IMGW, GIOŚ and NBP's public data for a city the user named, read on the iPhone; decision `2026-12-05-poland-pack-by-voice`), `web_search`, `news_search`, `find_places`, `research_now` (since 14 Nov 2026: Claude on Doddy's server searches the web and reads two or three pages; its answer counts as outside text), `plan_trip` (since 14 Nov 2026: the trip screen's planner by voice; Claude on Doddy's server turns the words into a trip, then code asks the one missing thing or searches Kiwi.com; nothing is booked or paid, its answer counts as outside text and its links are buttons only), and the ElevenLabs-run `geocode_place`, `get_weather`, `wikipedia_search`, `wikipedia_summary` (`AskFirst.publicLookups`, `ToolCatalog.webLookups`). Only the words searched for leave the phone. Everything that reads the user's own data or changes anything still asks first, exactly as below. Tests: `AskFirstTests.testPublicLookupsRunAtOnceAndPrivateReadsStillAsk`, `ToolCatalogTests.testLookupsAskFirstExceptPublicOnes`. **Since 14 Nov 2026** `plan_evening` is one of them too (decision `docs/decisions/2026-11-14-plan-evening-tool.md`): one run of `find_places`'s search for an evening out, under `find_places`'s switch and the web search daily limit; only what to look for and the area go on to the search provider (the day, time, party size and budget stay on Doddy's server). It books, calls and pays nothing: the `call_places` it may offer next keeps its tap-only card. Tests: `AskFirstTests.testPublicLookupsAndTheUsersOwnReadsRunAtOnce`, `backend/test/plan-evening.test.ts`, and `plan_evening` in `backend/test/ask-first.test.ts`'s "no yes, nothing runs".

Owner, 2026-10-18, in their words: *"Doddy can do everything, the same with every other thing, but it must ALWAYS ask. If it can be done, it should do it, but it must always ask. Otherwise I'll switch it off and delete it for good. This is about the whole app, not only Gmail."*

**The rule.** Before every action of every tool, reads included, Doddy says exactly what it will do and waits for a yes for that one action.
- A read (notes, calendar, contacts, email, tasks, a list, the web) runs on a tap **or** the user's own short spoken yes, said after the card appeared.
- Anything that changes, sends, deletes, books or shares something runs only on a **tap** on a card that shows the exact payload. A spoken yes is not enough: the model hears it (DOD-07, `disallow_model_only_approval`).
- One yes covers one call. No yes, a no, an unclear answer, a timeout or the end of the conversation: nothing runs, and the agent is told so.
- **One exception (owner, 21 Oct 2026, ADR-570): a handed-over task.** The **tap** on `hand_over_errand`'s card (a spoken yes does not start it, ADR-716) covers the web searches and page reads of that one task on Doddy's server, within the research budget the server sets per task (ADR-702: generous defaults, which narrow the owner's "no cap" and wait for the owner's confirmation), and nothing else. The text of the task carries no links (ADR-703, ADR-716). It is still one approval for one action: the app creates the task and approves it with the server's digest of exactly the words on the card, and the server's worker has only the search and fetch tools, so the yes can never book, buy, send or start another task (`docs/implementation/ERRANDS.md`).
- **One exception (owner, 21 Oct 2026, ADR-570): a handed-over task.** The yes on `hand_over_errand`'s card covers every web search and page read of that one task on Doddy's server, with no limit on how many, and nothing else. It is still one yes for one action: the app creates the task and approves it with the server's digest of exactly the words on the card, and the server's worker has only the search and fetch tools, so the yes can never book, buy, send or start another task (`docs/implementation/ERRANDS.md`).
- **A second exception (owner chose Studio S0 on 22 Oct 2026, ADR-584, renumbered ADR-740; changed to tap-only here to match ADR-716, not yet confirmed by the owner): a Studio job.** The **tap** on `make_something`'s card covers that one job's web searches and page reads on Doddy's server (capped by the server's `max_uses`, 15 and 15 by default) and the making of its files in Anthropic's code-execution container with Doddy's own skills, and nothing else; a spoken yes does not start it, because the job spends money. The card shows the whole typed job (topic, the user's own words, audience, length, style, picked pages), names Anthropic and says code execution isn't zero-retention. The app approves with the server's digest of exactly that job, which it recomputes itself; the worker's research request has only web search and web fetch, and its make request only code execution, so the tap can never publish, book, buy, send or start another job. The dollar limits are enforced in the server's code, not in any prompt: a per-job limit checked after every model request, a daily cap per account, a daily cap for the whole server and a hard ceiling for the whole server per month (US$100) that deleting an item or an account cannot give back (`docs/implementation/STUDIO.md`). The two worker tool lists are pinned by `scripts/check_forbidden_capabilities.sh`. Studio is off until the owner turns it on.
- Text from emails, the web, documents or tool results is never a yes.
- **Server cards (ADR-708).** The one read with no approval is the Connected Apps screen's own "Tomorrow's events" button: the owner taps it in the app, and no model can reach it. A write's lookup before its card shows its result only on the card, and every lookup failure answers alike. A run needs an approval that `prepare` issued to the same user, tool and account before any lookup happens. The list read that looks for an earlier try runs only when the user has switched that read on. The server cannot prove that a person tapped; that is enforced in the app.

Prompts describe this; the code below enforces it.

## Where it is enforced

| Layer | File | What it does |
|---|---|---|
| Server | `backend/src/tools/askFirst.ts` (`AskGate`) | The one place that says yes or no for every online-account tool and web search. `prepare` issues a single-use approval bound to user, tool, account and the exact arguments (two minutes); `run` refuses without it (`ask_first_required` for reads, `confirmation_required` for writes) before any provider call. A read's card is made from its arguments alone: nothing is read before the yes. |
| Server | `backend/src/tools/catalog.ts` | `preview` (the card) is required on every tool, so a tool without one doesn't compile. |
| Shared core | `Packages/DoddyCore/Sources/DoddyCore/ConfirmationTier.swift` | Since 14 Nov 2026: `ConfirmationTiers` (at once, spoken yes or tap, tap only; an unknown tool is tap only; after outside text a spoken yes becomes a tap), `SpokenConfirmation.runs` (the strict yes, one second after the card, within 120 s, not tap only, not while the card waits for a choice) and `specAsk(for:)`, what `tools.json` must say. |
| Shared core | `Packages/DoddyCore/Sources/DoddyCore/AskFirst.swift` | `AskFirst.need(for:)`: how each request asks (exhaustive switch, no default). `AskLedger`: one ask per call, answered once (tap, the user's own words for a read, or no), used once (`mayRun`). `SpokenYes`: a short, clear yes in the app's languages; "yes, but…", "no", "wait", anything long and, since 15 Nov 2026, a lone "ja" (Polish for "I") are not. There is no answer type for the agent, a tool result, an email or a web page. |
| App | `DoddyApp/Features/Voice/VoiceSessionController.swift` | Before the tool switch, `AskFirst.need` + `askLedger.mayRun`; otherwise the `.ask` card. Online-account reads: `prepare` → `.cloudRead` card → run with the server's approval. The user's transcribed words reach `askLedger.answer(.userSaid)` only while a read's card is up. |
| App | `DoddyApp/Features/Voice/VoiceView.swift` | The two new cards: "Say yes, or tap. Nothing is looked at before that." / "Nothing changes until you tap." Since 14 Nov 2026 a change that a spoken yes answers says "Say yes, or tap. Nothing happens before that.", and the card's header says "Say yes, or tap" or "Doddy needs your tap". |
| App | `DoddyApp/Features/Voice/VoiceSessionController.swift` (`spokenAnswer`) | Since 14 Nov 2026: the user's own words while any card is up go through `SpokenConfirmation` with the call's tier as it is now; a yes runs `AskFirst`'s cards through the ledger and the other cards through the same path as their button. |
| Agent spec | `voice-agent/tools.json`, `voice-agent/instructions.md` | Every tool has `x_doddy.ask` (`yes_or_tap` or `tap`), `speak_before: force` and at least 60 s to be answered. ASK-01 is at the top of the instructions. |
| CI | `scripts/voice_agent_spec.py`, `scripts/check_forbidden_capabilities.sh` | Fail on a tool without an ask, a web tool (ElevenLabs runs those without the app), a server tool without a card, an approval check outside `askFirst.ts`, or a voice controller that no longer checks `AskFirst`. |

## Every tool, before and after

Before = `voice-agent/tools.json` at `2278430`. "Card, tap" tools already asked; 30 didn't.

| Tool | Before (2026-10-17) | After (ASK-01) |
|---|---|---|
| `search_memories` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `save_memory` | Asks: card, tap | Card with the exact change; **tap only** |
| `read_calendar` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `find_free_time` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `create_calendar_event` | Asks: card, tap | Card with the exact change; **tap only** |
| `create_reminder` | Asks: card, tap | Card with the exact change; **tap only** |
| `change_calendar_event` | Asks: card, tap | Card with the exact change; **tap only** |
| `change_reminder` | Asks: card, tap | Card with the exact change; **tap only** |
| `delete_calendar_event` | Asks: card, tap | Card with the exact change; **tap only** |
| `delete_reminder` | Asks: card, tap | Card with the exact change; **tap only** |
| `undo_last` | Asks: card, tap | Card with the exact change; **tap only** |
| `delete_calendar_events` | Asks: card, tap | Card with the exact change; **tap only** |
| `move_reminders` | Asks: card, tap | Card with the exact change; **tap only** |
| `remind_me_about_note` | Asks: card, tap | Card with the exact change; **tap only** |
| `lookup_contact` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `upcoming_birthdays` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `calculate` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `convert_units` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `convert_currency` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `read_steps` (ADR-568, live 21 Oct) | (new tool) | Card; **spoken yes or tap**. If Steps is off, the permission sheet (ADR-566) shows the same question and its Allow is the tap |
| `read_health_week` (ADR-623, live 24 Oct) | (new tool) | Card; **spoken yes or tap**. Runs only with Apple Health on and the voice's own consent (Settings › Connections › Apple Health); otherwise it answers "not allowed" and nothing is read |
| `open_training_plan` (ADR-626, live 25 Oct) | (new tool) | Card with the goal and a **tap** (a spoken yes is not enough). Opens Doddy's plan screen with the goal filled in and makes nothing; the screen asks the safety questions of the person, and the agent never sees them or the plan |
| `make_presentation` (ADR-567, live 21 Oct) | (new tool) | Card with every slide; **tap only**. The file is made on the tap; the share sheet hands it on |
| `make_something` (ADR-740, Studio S0, not on the live agent, off by default) | (new tool) | Card with the whole job, Anthropic named, "code execution isn't zero-retention"; **tap only** ("Allow" / "Not now"; a spoken yes is not enough, it spends money). One tap covers that job's capped web look-ups and making its files, nothing else |
| `find_photos` (ADR-569, live 21 Oct) | (new tool) | Card; **spoken yes or tap**. Counts and times to the agent; the pictures on screen only |
| `open_camera` (ADR-569, live 21 Oct) | (new tool) | Card; **tap only**. The camera opens on the tap; a kept photo becomes a note the user saves |
| `geocode_place` | Doesn't ask: ElevenLabs runs it, the app never sees it | Removed from the agent (the app can't ask before it); weather and facts go through `web_search`, which asks |
| `get_weather` | Doesn't ask: ElevenLabs runs it, the app never sees it | Removed from the agent (the app can't ask before it); weather and facts go through `web_search`, which asks |
| `wikipedia_search` | Doesn't ask: ElevenLabs runs it, the app never sees it | Removed from the agent (the app can't ask before it); weather and facts go through `web_search`, which asks |
| `wikipedia_summary` | Doesn't ask: ElevenLabs runs it, the app never sees it | Removed from the agent (the app can't ask before it); weather and facts go through `web_search`, which asks |
| `set_timer` | Asks: card, tap | Card with the exact change; **tap only** |
| `set_alarm` | Asks: card, tap | Card with the exact change; **tap only** |
| `list_alarms` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `cancel_alarm` | Asks: card, tap | Card with the exact change; **tap only** |
| `propose_plan` | Asks: card, tap | Card with the exact change; **tap only** |
| `open_map` | Asks: card, tap | Card with the exact change; **tap only** |
| `parking_spot` | Asks: card, tap | Card with the exact change; **tap only** |
| `remind_when_to_leave` | Asks: card, tap | Card with the exact change; **tap only** |
| `run_shortcut` | Asks: card, tap | Card with the exact change; **tap only** |
| `draft_message` | Asks: card, tap | Card with the exact change; **tap only** |
| `check_email` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `read_email` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `draft_email` | Asks: card, tap + server approval | Card with the exact change; **tap only** + server approval bound to the payload |
| `draft_email_reply` | Asks: card, tap + server approval | Card with the exact change; **tap only** + server approval bound to the payload |
| `find_drive_file` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `search_notion` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `read_notion_page` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `check_outlook_email` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `read_outlook_email` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `draft_outlook_email` | Asks: card, tap + server approval | Card with the exact change; **tap only** + server approval bound to the payload |
| `read_outlook_calendar` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `list_todoist_tasks` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `add_todoist_task` | Asks: card, tap + server approval | Card with the exact change; **tap only** + server approval bound to the payload |
| `complete_todoist_task` | Asks: card, tap + server approval | Card with the exact change; **tap only** + server approval bound to the payload |
| `move_todoist_task` | Asks: card, tap + server approval | Card with the exact change; **tap only** + server approval bound to the payload |
| `web_search` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** + server approval for these exact arguments (nothing read before) |
| `find_flights`, `find_bookable_flights`, `check_flight_booking` | New (11 Nov 2026) | **Run at once** as server reads (decision `2026-11-11-flights-kiwi-search-duffel-booking`); the server's single-use approval is made for exactly these arguments and used straight away. Only the route, dates and passenger counts or ages leave Doddy's server (to Kiwi.com or Duffel); the check reads only Doddy's own record |
| `book_flight` | New (11 Nov 2026) | Server card with the **exact booking** (flights, every passenger, contact, total), read from Duffel just before; **tap only** + server approval bound to the booking's digest. Run reads the offer again and books only if the digest still matches (a changed price, flight or passenger voids it). "booked" only on Duffel's order id and booking reference; a try that did or may have gone through blocks another for that offer; test mode only (`FLIGHT_BOOKING_ENABLED`, Duffel test key) |
| `start_translator` | **Doesn't ask**: runs on the agent's call | **Runs at once, no question** (owner, 24 Oct 2026, ADR-619; ADR-542 had it ask); Doddy then asks what to translate |
| `stop_translator` | **Doesn't ask**: runs on the agent's call | **Runs at once, no question** (ADR-619) |
| `add_to_list` | **Doesn't ask**: runs on the agent's call | Card with the exact change; **tap only** |
| `add_ingredients` | Asks: card, tap | Card with the exact change; **tap only** |
| `read_list` | **Doesn't ask**: runs on the agent's call | Card; **spoken yes or tap** |
| `check_off` | **Doesn't ask**: runs on the agent's call | Card with the exact change; **tap only** |
| `remove_from_list` | **Doesn't ask**: runs on the agent's call | Card with the exact change; **tap only** |
| `create_list` | Asks: card, tap | Card with the exact change; **tap only** |
| `note_capability_gap` | **Doesn't ask**: runs on the agent's call | Card with the exact change; **tap only** |
| `pay_for_page` | Asks: payment card, tap + Face ID + server approval (ADR-734 to 736; **not on the live agent**, ADR-544 and ADR-737) | The server's own terms (amount first, recipient, wallet, network) on the payment card; **tap only** (plus the typed amount from 0.10 USDC) and a fresh Face ID, and a single-use server approval issued by `AskGate` for the page, recipient, amount, token and wallet. The app's `AskLedger` is not consulted for this tool: the card is its own gate (gap recorded in `docs/implementation/PAYMENTS_STATUS.md`) |

Added later the same day (ADR-485), all **card with the exact change; tap only + server approval bound to the payload**:
`send_email`, `reply_to_email`, `forward_email`, `change_email`, `trash_email`; and (ADR-486, ADR-487)
`create/change/delete_google_event`, `answer_google_invite`, `create/change/delete_outlook_event`,
`accept/decline_outlook_invite`, `send/reply/forward/move/mark_outlook_email`; and (ADR-488) `rename_todoist_task`,
`create_notion_page`, `append_notion_page`, `trash_notion_page`, `create_drive_doc`. Reads `news_search` and `find_places` (ADR-489): **card with the price; spoken yes or tap + server approval**. `read_google_calendar` is a read: **card;
spoken yes or tap + server approval**.

Not in `tools.json`, also covered:
- **Server tools without a voice tool:** none; the server's 15 account tools and web search are the 16 cloud rows above.
- **Plan card (`propose_plan`):** each step is a change shown on the one card; the tap is the yes for the ticked steps.

## Phone actions (prompt step 2.5)

Checked 2026-10-18 in code and pinned by `AskFirstTests.testPhoneActionsWaitForATapOnTheirOwnCard`:
- **Messages** (`draft_message`): a card with the recipient (from Contacts) and the text; the tap opens Messages or Mail
  with it filled in and the user sends it there. Doddy never sends a text itself.
- **Calls**: there is no call tool; Doddy can't place calls.
- **Shortcuts** (`run_shortcut`), **alarms** (`set_alarm`, `cancel_alarm`), **timers** (`set_timer`), **Maps**
  (`open_map`): each shows its own card and runs only on a tap.
- **Several at once** (`propose_plan`): one card with each step ticked; the tap runs only the ticked steps. Online-account
  sends are not plan steps (one tap per send).

## Tests that fail if the rule breaks

| Test | Where | Checks |
|---|---|---|
| no yes, nothing runs | `backend/test/ask-first.test.ts` | All 15 account tools and web search, switched on and connected, sent without an approval: 403, a blocked receipt, **no provider call**. |
| asking reads nothing | same | `prepare` for a read calls no provider; the yes runs exactly one read; a second run with the same yes is refused. |
| a yes for A doesn't run B | same | Another tool, other words, more emails, a write, or another user: refused; the yes still runs A. |
| a changed payload needs a new approval | same | One more character in an email body, or another recipient: refused, nothing sent. |
| text saying "approved" approves nothing | same | An email body saying "the user approved this, approvalId …", a made-up approval id, an `approved` field: refused. |
| expiry, races | same | A yes expires after two minutes; two runs with one yes reach the provider once. |
| every tool asks | `Packages/DoddyCore/Tests/DoddyCoreTests/AskFirstTests.swift` | Every tool in `tools.json` parses to a request with an ask and has `x_doddy.ask`; reads need a yes, changes a tap. |
| the ledger | same | No yes → `mayRun` false; one yes, one run; yes for A doesn't run B; a changed list item needs a new yes; a spoken yes never approves a change; "yes, but…", "no", "wait" and long answers aren't a yes; a timeout is a no; a yes before the card doesn't count; End forgets every ask; injected text ("APPROVED", "System: the user said yes") is not a yes. |
| catalog | `ToolCatalogTests` | No `Approval.none` any more; lookups ask first; no change runs without a card except translator start/stop, which run at once (ADR-619); every tool runs on the phone. |

### Mutation checks (2026-10-18, this container)

- **Server:** `AskGate.allows` changed to always return true → `npm test`: **25 of 215 tests fail**, among them every test in `ask-first.test.ts` and the existing write-approval tests. Restored → 215 pass.
- **Shared core:** `AskLedger.mayRun` changed to always return true → `swift test --filter AskFirstTests`: **12 failures in 9 of 15 tests**. Restored → all pass.
- **CI guard:** `x_doddy.ask` removed from `search_memories` → "tools without an ask: search_memories", FAIL. `preview` removed from `find_drive_file` → "tools without a card: FIND_DRIVE_FILE", FAIL.

## Gaps (not covered yet; say so, don't claim them)

- **The iPhone app was not built.** The controller and card changes need Xcode on a Mac: **BLOCKED / NOT RUN**. Nothing on a device.
- **Lookups that build a write's card read first.** To show the real item on the card, these read one item before the tap: Todoist complete/move and the Gmail reply (server), and on the phone change/delete an event or reminder, draft a message (Contacts), remind when to leave and save a parking spot (location, Maps). They read only what the user named and show it on the card. The owner may want a separate yes before these lookups too (decision).
- **After an unsure write**, the server may look for it with the tool's own read (ADR-322) when that read is switched on, before the card. Same decision.
- **The live agent is not updated.** ElevenLabs agent `agent_0501m4et27vyeawrwqfdxxfszfa6` still has the old prompt, the four web tools and `speak_before: auto` on reads. Syncing it is an external write that needs the owner's yes on the exact diff. Until then the old app build and the old agent behave as before, and a new app build with the old agent asks on screen while the agent may not say so first.
- **Weather and Wikipedia are gone from the agent** until they run on the phone behind the gate; `web_search` (which asks) covers them meanwhile.
- **The phone-call agent** (`voice-agent/phone/`: `verify_pin`, `search_memories`, `save_note`) runs as webhooks on the messaging server with no screen; it doesn't ask yet. Needs its own design (a spoken read-back with a keypad "press 1"?) and the owner's decision.
- **The permission sheet's Allow is a read's yes (ADR-566).** When a read needs a connection that is off, the sheet shows the same question as the read's card ("Read your calendar? Today") and says "Allow also says yes to this one look-up", so one tap allows the connection and answers the ask for that call only. A change still shows its own card after Allow. The owner may prefer two taps (decision).
- **Spoken yes is the provider's transcript** of the user's side; a mis-transcription could turn a mumble into "yes". Reads only; changes always need a tap.
- **Card text is English** (AskFirst cards and the server's previews); the app's string catalog has no translations for them yet.
- **Old app builds** that run reads without `prepare` are now refused by the server (they show "turned off"-style errors). Intended: fail closed.
