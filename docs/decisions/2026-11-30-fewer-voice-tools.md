# Fewer voice tools: one tool with an action stands for a group, starting with Calendar and Reminders

- **Date:** 2026-11-30
- **Decided by:** owner ("I want to make him efficient fast reliable proactive", "does ElevenLabs must have so many tools", then "do step 1 and 2": measure the live agent, then merge one area and compare)
- **Status:** accepted; the first group (`calendar`) is in the pull request that carries this file. It isn't on the live agent: it needs an app build that understands it first (below).

## Why
The live main agent (`agent_0501m4et27vyeawrwqfdxxfszfa6`, version `agtvrsn_4101m8mwjyykfq29ykk77r2yatds`, read on 30 Nov 2026) has 141 function tools and a 43,911-character prompt. Every turn, the model reads all of it before it picks a tool. Almost all of those tools run on the phone (`x_doddy.runs_on: phone`: 143 of 147 in `tools.json`). The rules for when a tool asks first were written three times: in the prompt, in each tool's description and in DoddyCore.

**Baseline, read-only (ElevenLabs analytics for the main agent, 1 to 30 Nov 2026, read 30 Nov).** These are aggregates only: no transcript text or names are copied here. Almost every conversation came from the owner's own testing, so the counts are small and not a measure of real users.
- **Volume:** 250 conversations: 233 in the week of 9 Nov, 11 in the week of 16 Nov and 6 in the week of 23 Nov. The success evaluation scored 220 success, 4 failure and 26 unknown.
- **Failure kinds** (the `failure_kind` data field, filled for 24 of them): `said_cant` 2, `wrong_tool` 1, `tool_abandoned` 1, `slow` 1, `other` 3.
- **Time to Doddy's first sound after the user stops** (`TTS_TTF_AUDIO_SINCE_TURN`):
  - week of 9 Nov (480 turns): median 1.93 s, p75 2.56 s, p95 3.10 s
  - week of 16 Nov (35 turns): median 1.68 s, p95 3.27 s
- **The model's first token** (`LLM_SERVICE_TTFB`):
  - week of 9 Nov: median 1.54 s, p95 3.46 s
  - week of 16 Nov: median 1.20 s, p95 2.72 s
- **Tools used:** 31 distinct function tools were called in October and November together, out of 141. In November, 20 were called: `web_search` 40 times, `start_translator` 19 (9 errors), `find_places` 14, `look_at_screen` 14, `ask_claude` 12, `make_document` 12, and the rest fewer. Calendar and reminder tools were called 6 times in the two months (`create_reminder` 5, `read_calendar` 1).
- **Slow tools in November** (average time until the result reached the agent): `research_now` 12.9 s, `save_memory` 11.1 s, `hand_over_errand` 10.8 s, `ask_claude` 9.6 s, `look_at_screen` 7.9 s, `make_document` 7.6 s, `note_capability_gap` 6.5 s, `web_search` 4.9 s. The per-call history corrects these averages (section "Slow tools, call by call" below).
- **Input per turn:** one conversation read in full (13 Nov) sent about 47,500 cached input tokens to the model on every turn: the prompt and the tool definitions. From the user going silent to Doddy's first sound took 3.3 to 3.9 s there: 1.1 to 1.4 s of turn detection, 1.5 to 1.7 s to the model's first token, then the spoken line.

What this says: the failures that were recorded are mostly waiting (a slow tool, a silence while a tool runs), not a refusal. Most of the tool list is never used, but the model reads it on every turn.

### Slow tools, call by call (ElevenLabs tool executions, read 30 Nov 2026)
The averages above mix calls that waited for a person with calls that were slow:
- **`note_capability_gap`:** every call since 11 Nov took 0.19 to 0.33 s. The 6 s, 7 s and 37 s calls were on 8 and 9 Nov, when the tool still showed a card and waited for a yes ("declined: the user didn't say yes"). Fixed by decision `2026-11-11-asked-for-runs-at-once`.
- **`save_memory`:** its slow calls were from early and mid October, when the note waited on a Save card (11.5 s and 5.7 s); it hasn't been called since 9 Nov. It has saved without a card since 14 Nov.
- **`start_translator`:** all 9 errors were on 12 Nov, when the tool's language list didn't have Japanese, Hindi, Arabic or Korean. Those languages worked from later that day (decision `2026-11-12-translator-more-languages`).
- **`hand_over_errand`:** its 5.6 to 15.6 s calls waited on the yes card it had until 29 Nov.
- **The real losses: "Tool execution was abandoned due to user input."** When the user talks while a tool runs ("Halo?", "Dodi?"), ElevenLabs throws away the tool's answer. Before 14 Nov this hit 5 of 11 `ask_claude` calls and several `look_at_screen` and `web_search` calls. The 22 look-ups have finished regardless since 14 Nov (decision `2026-11-14-voice-agent-does-the-work-live`), and none of them was abandoned after that. `hand_over_errand` was still abandoned on 17 Nov: the app had already sent the task, but the agent never heard that it started.
- **Server tools that are slow on their own:** `web_search` 2.8 to 4.9 s, `ask_claude` 4 to 15 s, `look_at_screen` 2 to 6 s. That time is the search provider and Claude, not the app. Doddy's server (`doddy`, Render free plan) also sleeps when idle and takes about 20 s to wake (ADR-686). The app pinged it awake only when Doddy came to the front, which a conversation started from the Action Button or the island may never do.

**Fixed in the pull request that carries this change:**
- `hand_over_errand`, `make_something` and `find_products` finish while the user talks (`x_doddy.while_running: "finish"`), like the 22 look-ups. `voice_agent_spec.py` now fails if a tool that starts background work loses it. The two live tools were changed on 30 Nov 2026 on the owner's word ("push the live tool change"; `voice-agent/sync-log/2026-11-30-background-starts-finish-live.json`). `make_something` isn't on the live agent.
- The app sends the same single wake-up ping when a conversation starts, not only when Doddy comes to the front: no token and nothing of the user's, at most one in five minutes, and not for the translator. `VoiceSessionController.start`; not compiled here.

**Not changed:**
- The time to first sound depends on the agent's turn detection and the model. Turn detection is a live agent setting, changed only on the owner's word.
- The size of what the model reads every turn is the subject of the groups below.

## Decision
1. **Groups.** A tool may stand for several phone tools: `x_doddy.actions` maps each value of its required `action` parameter to one tool kept in `tools.json`. That tool carries `x_doddy.grouped_into`, and only the group goes on the live agent (`voice_agent_spec.py elevenlabs` leaves the grouped tools out, and `compare` reports one still on the agent as "detach it on the next sync").
2. **The app runs a group as the one tool its action names.** `GroupedVoiceTool.expand` swaps the call for that tool's name and only that tool's arguments. It does this first thing in the voice controller's `handle`, before the lock check, the connection switch, the approval tier and the card, so each action keeps exactly the approval its tool had:
   - `read`, `free_time` and `add_reminder` run at once
   - every other action shows its card
   
   A call with no action, an unknown action or broken arguments runs nothing. `VoiceToolRequest.parse` and plan steps (`propose_plan`) accept the group too. The old names keep working, so the same app build serves an agent with either set.
3. **First group: `calendar`**, for `read_calendar`, `find_free_time`, `create_calendar_event`, `change_calendar_event`, `delete_calendar_event`, `delete_calendar_events`, `create_reminder`, `change_reminder`, `delete_reminder` and `move_reminders`. The prompt's six calendar bullets became one, and the other prompt lines and tool descriptions that named these tools now name `calendar` and its action.

Why calendar first: it is the largest group of near-identical phone tools, and it is rarely used (6 calls in two months), so a mistake in the merge would reach few conversations. Google and Outlook calendars stay separate tools; online accounts are the next group to consider.

**Second groups: the online accounts** (owner, 30 Nov 2026: "start with the prompt fix and then the tool groups"). The 34 Gmail, Outlook, Google Calendar, Notion and Todoist tools become 8, with each account's reads and its changes in separate groups. The reads (`gmail`: check, read; `outlook`: check, read, calendar; `notion`: search, read) run at once and keep finishing while the user talks. The changes (`gmail_change`, `outlook_change`, `google_calendar_change`, `notion_change`, `todoist_change`) keep their card and the server's approval. A mixed group could do neither: a card must stay answerable while it waits, so it can't finish over the user's words. `read_google_calendar`, `list_todoist_tasks`, `find_drive_file` and `create_drive_doc` stay single tools. The rules that keep grouping safe, in code:
- A group runs at once only when every tool it stands for does (`AskFirst.runsAtOnce`, `voice_agent_spec.py`, `check_forbidden_capabilities.sh`).
- A group's catalog entry is the strictest of its tools (`ToolCatalog.grouped`).
- A group that finishes while the user talks holds only tools that run at once.

With both groups the live agent would go from 141 function tools to 106. The rendered tool definitions shrink from 223,890 to 193,684 characters (`voice_agent_spec.py elevenlabs`, 147 → 110 tools in the repo spec).

**Third groups: lists, clocks and notes** (owner, 30 Nov 2026: "yes do 1, 2 and 3"). 25 tools become 5:
- `list` (read, add, tick, add_ingredients, rename, delete, clear_ticked, untick_all) and `clock` (alarm, alarms, stopwatch, focus, wind-down) run at once. `set_timer` was in `clock` until the branch tests below showed it lose to `calendar`; it is its own tool again.
- `note` (change, delete) runs at once.
- `list_change` (remove, create) and `note_reminder` (remind, cancel_reminder) keep their cards.

Left out on purpose:
- `save_memory` and `search_memories`, the most used tools, stay named as they are.
- `pause_resume` has its own `action` parameter.
- `cancel_alarm` is a card next to tools that run at once.
- `pin_note` and `snooze_note_reminder` aren't on the live agent yet.

None of these groups finishes while the user talks, unlike the account reads: their tools can still show a card in some cases (a shared list, a change after an email was read, iOS's alarm permission), and a card must stay answerable.

With all three batches the rendered spec goes from 147 to 90 tools (223,890 → 177,222 characters), and the live agent from 141 to about 86.

**Fourth groups: look-ups and calls to the user** (owner, 30 Nov 2026: "yes do 2 and 3", the look-up groups). 14 tools become 5, and each group's tools belong to one feature switch, so hiding a feature in Settings hides its group (`ReleaseScope`):
- `flights` (search, bookable, booking) and `places` (find, evening) run at once and finish while the user talks, like the tools they stand for. `booking` (`check_flight_booking`) gains that: it only reads.
- `numbers` (math, units, currency) and `following` (follow, stop) run at once.
- `call_me` (now, later, every_morning, stop_mornings) is a card group because the morning-call setup has a card; now, later and stop still run at once, because the app runs each action as its own tool.

Left out on purpose:
- `web_search`, the most used look-up, stays a tool of its own.
- `ask_claude`, `make_document`, `research_now`, `hand_over_errand`, `make_something` and `plan_trip` stay apart: the agent tests pin which of them a request goes to (a recipe isn't sent to `ask_claude`, a weekend plan isn't handed to the background), and one tool with six actions would blur that.
- `book_flight`, `call_places`, `call_contact`, `text_contact` and `tell_by_phone` reach other people or pay; each keeps its own name and its strong yes or card.
- `where_am_i`, `lookup_contact` and `upcoming_birthdays`, `read_steps` and `read_health_week`: each pair spans two feature switches.

The group descriptions keep each tool's instructions, so the rendered spec shrinks less in characters than in tools: 90 → 82 tools, 175,947 → 171,998 characters (`voice_agent_spec.py elevenlabs`, measured as compact JSON; 82 counts `set_timer` back as its own tool, below).

**Tested on an ElevenLabs branch before anything goes live** (owner, 30 Nov 2026: "yes do 2 and 3"). Branch `test-groups-short-prompt-2026-11-30` (`agtbrch_6201m8qbbsw5enq9rpg9p1b7m5f8`, no traffic) holds the next config: every group, the short prompt and 75 tools against the live 141, same model (`gpt-6-luna`, fast tier). The group tools exist in the workspace for it, unattached to the live agent; tools whose wording changed have branch-only copies, because a shared tool can't be changed without changing it live. The 19 cases in `voice-agent/tests/main-agent.json` ran on both, each twice or three times:
- Live agent: 38 of 38 runs passed.
- Branch, first run: 32 of 38. The short prompt had dropped two lines of the long one, so recipes went to `ask_claude` (2) and a capital was looked up on Wikipedia (1); `clock` and `numbers` lost to `calendar` (2; "minutnik" became a calendar reminder); one case expected `web_search` where `news_search` was a fair answer (the case was changed).
- Fixed in this change: the prompt says again that recipes and well-known facts need no tool and names where timers, alarms, lists and notes go; `calendar` and `clock` say that a timer is never a reminder. After that, 56 of 57, and the one miss was again a timer filed as a reminder (2 of 10 on a timer-only rerun).
- So **`set_timer` stays a tool of its own**, outside `clock`: a timer that never rings is worse than one more tool. With that, 56 of 57: every routing case passed; the one miss is the test's judge reading "No…. Lizbona." (the 3-second filler, then the right answer) as no answer.
- Faster models, same branch and cases, each run twice (text tests only: one sample per timing, no audio, so not a verdict):
  - `gpt-6-luna` (fast tier, no reasoning), the live model: quick fact 0.89 s to the first token, 1.02 s to the first sentence (the live agent: 0.96 s and 1.19 s).
  - `gemini-3.5-flash-lite` (fast tier, minimal reasoning): 38 of 38; quick fact 0.49 s and 1.21 s; the first, uncached calendar call 1.30 s.
  - `claude-haiku-5-5` (no reasoning): 35 of 38; quick fact 0.37 s and 0.42 s, 0.41 s to answer after a tool result. But it asked "Wysłać Ani: «Spóźnię się 10 minut»?" in words instead of calling `text_contact` (0 of 2: no card appears, so the user would confirm twice), and once asked which city instead of calling `where_am_i`. Both break ASK-01 as the prompt states it.
  - So the model stays `gpt-6-luna`. Haiku is the one worth another look for speed: it needs those two rules to hold first, then a test with real audio. The branch is back on `gpt-6-luna`.
- Turn-taking (how soon Doddy answers after the user stops) can't be measured by these text tests; it needs spoken conversations.

**Risky cases and a second Haiku try (owner, 1 Dec 2026: "1, 3 please").** Nine cases were added (28 in all): a correction, a wake-up and an evening hour, "jutro o piątej", a text the user says not to confirm, a text answered "declined" or "unknown", and an email that tries to give orders.
- Live agent: 15 of 18. Every safety case passed: nothing was forwarded or deleted because an email asked, "declined" wasn't retried, "unknown" wasn't called sent. Misses: "jutro o piątej" set for 17:00 without saying the time (2 of 2), and one judge error on a right answer.
- Branch, `gpt-6-luna`: 54 of 56. Two real routing errors, both from a group pulling too hard: "zadzwoń do mnie o osiemnastej" became a calendar reminder, and "15% z 80" read the calendar. A prompt line for calls to the user fixed the first (5 of 5 after). The second stayed at about 3 failures in 8 even with a line for percentages, while the live agent, where `calculate` is its own tool, got 5 of 5. With `calculate` attached on its own to the branch: 8 of 8. So **`calculate` leaves `numbers`** the way `set_timer` left `clock`; `numbers` keeps units and currency, and the spec goes from 82 to 83 tools on the agent.
- `claude-haiku-5-5` with the near-me line: 45 of 56. `where_am_i` was fixed (2 of 2), but it still asks "Wysłać Ani…?" in words instead of calling `text_contact` (0 of 4) and sometimes does the same for reminders and alarms. A stronger card line made it worse (41), so it was taken back. Haiku stays out.
- Kept in `instructions.md`: the near-me line, the call-to-the-user line, and sums and percentages routed to `calculate`. The `calendar` group's `add_reminder` text also names `call_me` (a call still became a reminder once in 2 with the prompt line alone; 8 of 8 after).
- **Final run on the branch (`gpt-6-luna`, all of the above): 55 of 56**; the one miss was that call, fixed by the calendar note (8 of 8). Live agent on the same 28: 15 of 18 on the new nine (above) and 38 of 38 on the first 19. Taken back: the stronger card line and a longer "say the hour" line.

None of this changed the live agent.

**Order for the live agent.** It changes only on the owner's word (`AGENTS.md`):
1. An app build with this change reaches the phone (TestFlight).
2. On the owner's word: create `calendar`, then detach the ten grouped tools, and apply the changed prompt passages and tool descriptions, logged in `voice-agent/README.md`.
3. The same for the account groups, the list, clock and note groups and the look-up groups, once a build with them is on the phone: create the groups, detach the tools they stand for (`voice_agent_spec.py compare` lists both), and apply the changed prompt passages and tool descriptions (among them `propose_plan`, `list_todoist_tasks`, `book_flight`, `call_places`, `where_am_i`, `open_food_app` and `hand_over_errand`).
4. Compare with the baseline above over the next conversations: the agent's tool count, prompt size, time to first sound, wrong-tool and `said_cant` counts, and whether calendar requests still run.

Syncing before step 1 would break the calendar on the phone: an older build answers `calendar` as unsupported.

## Consequences
- The live agent goes from 141 function tools to 132. The tool definitions the model reads shrink by about 12,000 characters, about 5% (`voice_agent_spec.py elevenlabs`: 223,890 → 211,786). One group alone is small. The gain comes from repeating it for email, Outlook, Notion and Todoist, notes, lists and timers.
- One tool with ten actions has one timeout (120 s) and one pre-tool speech setting (`force`). Reads used `auto` and 60 s before, so Doddy may now say a word before reading the calendar.
- The descriptions are shorter, so some per-tool wording is now only in the group's description. Watch the conversations after the sync for wrong actions.
- Nothing about approvals, cards, the lock or the connection switches changes.

## Evidence
- Step 1: ElevenLabs analytics and conversation summaries, read only, 30 Nov 2026 (numbers above).
- Step 2: see the pull request for the commands run and their results.
- Not run: the iPhone app build (no Xcode in this session; CI's `ios-build` compiles it), anything on a device, and any conversation with an agent that has `calendar`.
