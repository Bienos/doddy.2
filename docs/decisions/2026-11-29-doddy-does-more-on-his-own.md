# Doddy does more on his own: he browses and shops on the web, keeps working after a conversation, contacts the user himself, and the user's voice answers every card

- **Date:** 2026-11-29
- **Decided by:** owner ("He should be still able to click through websites on his own and find something if I need … looking for the e-commerce, so use other apps as well", "He can contact me on his own", "he could also keep working after the conversation", "my voice should be enough", "he should be able to do anything I ask … specs shouldn't make him do less than he can. It actually should enhance him to do more", 29 Nov 2026)
- **Status:** accepted; nothing built yet. Built in steps, one pull request each (below). The live ElevenLabs agents change only on the owner's separate word ("push it live").
- **Replaces:** the tap-only rule after outside text (decisions `2026-11-14-untrusted-content-needs-a-tap`, `2026-11-27-voice-first-doddy` step 3 and 4: "after an email, a page or the screen was read only a tap works"); the yes card before `hand_over_errand`; the line "You can't … click through websites … use other apps … come back to the user by yourself … work on anything after the conversation ends" in `voice-agent/instructions.md`.

## Why
Doddy's tool list (`voice-agent/tools.json`, 145 tools) and prompt stop him short of what the owner wants: the background errand worker only reads (`server/messaging/src/errands/researcher.ts`: web search and web fetch, "Don't book, buy, sign up, fill in forms"), a task after the conversation needs a yes card, he never reaches the user unasked except a finished errand, and once outside text is read only a tap approves anything.

## Decision
1. **The user's voice is enough.** Every card can be answered by voice, also after an email, a page, a document or the screen was read. What stays, in code: the yes counts only from the user's own transcribed turn, said after the card appeared and not while Doddy is speaking (so Doddy's own voice reading a page aloud can't answer it); one yes covers the exact payload on the card, a changed payload needs a new yes; money, bookings and calls to other people still need the phrase naming the action ("tak, zapłać", "tak, zarezerwuj", "tak, dzwoń"). `pay_for_page` moves from tap + Face ID to that phrase, except where Apple's own payment sheet requires Face ID (a platform rule the app can't change).
2. **Doddy browses on his own.** The background worker gets a real browser on the server: it opens pages, clicks, scrolls, searches shops, compares prices and fills search forms on its own. Reading and finding run without asking. Putting something in a basket is fine; buying, booking, signing up, logging in to the user's accounts or sending a form to anyone shows the exact payload (shop, item, price, delivery, total) in Messages and a push, and runs only on the user's spoken phrase or a tap.
3. **Other apps, as far as iOS allows.** iPhone apps can't drive other apps (Apple's sandbox), so: shops are reached through their websites (step 2); apps are opened at the right place by their links (an Allegro, Amazon or food-app search already filled in), Shortcuts the user has run through `run_shortcut`, and the share sheet. Not promised: tapping inside another app.
4. **Doddy keeps working after the conversation.** A request that needs more than the conversation becomes a background task at once, with no card (it only reads and finds; anything it would buy or send waits per point 2). Doddy says in one line that he's on it and where the answer will arrive.
5. **Doddy contacts the user on his own:** a push, a message in Messages, a text to the user's own verified number (`text_me`) or a call (`call_me_now`) when a task finishes, something he follows changes (a price, news, a parcel, a flight), or a reminder is due. Kept: the user's quiet hours, the verified own number, a daily cap per channel, and a switch in Settings to turn each channel off.

Order of work, each a pull request:
1. Voice answers every card (DoddyCore `ConfirmationTiers`, `AskFirst`, `OutsideContent.swift`; the controller's echo guard), with tests.
2. Background tasks start without a card (`hand_over_errand`, `POST /v1/errands` approves on creation for read-only tasks).
3. Doddy reaches the user himself: finished tasks, followed things, with caps and the Settings switches.
4. The server browser for errands and shopping, with the approval step for anything that buys, books, signs up or sends.
5. App links for shops and food apps, filled in.
6. Prompt and tool descriptions in `voice-agent/`, then the live agent on the owner's "push it live".

## Consequences
- Doddy does far more without a finger on the screen. The trade (owner's choice): after a page or an email was read, a spoken yes now approves sends and changes; the echo guard and the payload shown on the card are what stop a page's words from approving themselves. Watch the conversation scores for any yes that came from outside text.
- A server browser costs more per task (time and model tokens) than search and fetch; the per-task budget in `server/messaging/src/errands/budget.ts` applies to it too.
- Unasked contact can become noise: the caps and the Settings switches are part of step 3, not later.
- The privacy policy and App Store answers will need to mention the browser and proactive messages before release (`docs/OWNER_QUEUE.md`).

## Evidence
None yet: this file records the decision. Nothing was built, compiled or run.
