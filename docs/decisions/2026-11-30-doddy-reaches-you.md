# Doddy reaches you on his own by one rule, and two switches in Settings decide how

- **Date:** 2026-11-30
- **Decided by:** owner ("yes do 1, 2 and 3", 30 Nov 2026, to "finish 'Doddy contacts you on his own'", step 3 of decision `2026-11-29-doddy-does-more-on-his-own`: "He can contact me on his own", with "a switch in Settings to turn each channel off" and "a daily cap per channel")
- **Status:** accepted; built in the pull request that carries this file. Not deployed: `doddy-messaging` deploys only on the owner's word (`docs/OWNER_QUEUE.md` 129).
- **Extends:** decision `2026-11-29-doddy-does-more-on-his-own`, step 3. That step built only the finished errand's text.

## Why
On 30 Nov six things told the user something unasked, all by **push only**: a price watch that triggered or failed, an "On my radar" alert, a leaflet deal, a finished Studio item, a finished task call, and a ready file. On an iPhone that can't get a push (none registered, the token invalid), the news was dropped silently. Only a finished errand fell back to a text, since 29 Nov.

There was also no switch at all. The 29 Nov decision asked for a switch per channel and a daily cap, "part of step 3, not later".

## Decision
**One rule** (`server/messaging/src/reachOut.ts`) for every unasked message:
1. **A notification**, when the user's "Notifications from Doddy" switch is on and an iPhone of theirs can get one. Switched off: nothing is sent, and **no text takes its place**. Turning notifications off means fewer interruptions, not a change of channel.
2. **A text to the user's own verified number, only when no notification can reach them.** It also needs:
   - the "Texts when a notification can't reach me" switch on
   - Texts from Doddy consent, with no STOP since
   - a time outside quiet hours in the user's own zone (the one the iPhone sends for calls, `call_settings.time_zone`, else Warsaw)
   - at most **3 unasked texts a day** (`UNASKED_TEXTS_PER_DAY`, counter `reach_out_text_account`, migration 044), inside the account's daily text cap
3. **Otherwise nothing is sent**; the result waits in the app, as it always does.

Who follows the rule:
- **All of it:** a finished errand, Studio item, task call and file, and a price watch that triggered or failed. Each keeps its own outbox keys, so the same event never sends twice.
- **Radar and deal alerts:** they respect the notifications switch but are never texted. They can come several times a day and would use up the three texts that results of the user's own tasks need.
- **No message carries words** from the task, the page or the story: only the fixed sentence each source already pushed, signed "Doddy:" as a text.

**Two switches**:
- On the server: `reach_out_settings`, migration 044, both on when there is no row, deleted with the account.
- Through `GET`/`PUT /v1/reach-out` (strict body).
- In the app: Settings › Phone calls › Memory, texts and history › "When Doddy reaches you". A switch shows only what the server answered, never an assumed state; a failed load says so and offers Try again. Polish is in `l10n/pl.json`; the other languages show English until translated.

Not in this step: a phone call when a big task is done (`call_me_now` stays something the user asks for), and alerts for parcels and flights (no source sends one yet). Each would follow the same rule when built.

## Consequences
- More news reaches a user whose iPhone can't get pushes, at most 3 texts a day, never at night and never with content.
- Errands keep texting as before, now inside the same switches, the user's own time zone and the daily cap of three.
- Two places where a user can turn Doddy's unasked messages off.
- **Privacy:** texts go through Twilio, as every text from Doddy already does. The privacy policy and the App Store answers must say Doddy contacts the user on his own before release (`docs/OWNER_QUEUE.md` 129).

## Evidence
- `server/messaging/test/reachOut.test.ts`, against real Postgres (7 cases): the switches and route; push first; nothing when notifications are off; a text only without a push device, outside quiet hours, in the user's own zone; no text without the switch, consent, for a push-only source; at most 3 a day; no double send.
- The full messaging suite: 1,354 tests, 0 failures.
- `Packages/DoddyCore/Tests/DoddyCoreTests/ReachOutTests.swift`: the client.
- `python3 -I tools/build_strings_catalog.py --check`: PASS.
- **Not compiled:** the iPhone app's Settings section (no Xcode here; CI's `ios-build` compiles it). Nothing was run on a device or a deployed server.
