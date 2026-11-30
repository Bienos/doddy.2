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
- **Slow tools in November** (average time until the result reached the agent):
  - `research_now` 12.9 s, `save_memory` 11.1 s, `hand_over_errand` 10.8 s, `ask_claude` 9.6 s, `look_at_screen` 7.9 s, `make_document` 7.6 s, `note_capability_gap` 6.5 s, `web_search` 4.9 s
  - For comparison, `note_capability_gap` averaged 0.2 s in October. It only writes one row on the iPhone, so 6.5 s points at the phone's side of the round trip, not the tool.

What this says: the failures that were recorded are mostly waiting (a slow tool, a silence while a tool runs), not a refusal. Most of the tool list is never used, but the model reads it on every turn.

## Decision
1. **Groups.** A tool may stand for several phone tools: `x_doddy.actions` maps each value of its required `action` parameter to one tool kept in `tools.json`. That tool carries `x_doddy.grouped_into`, and only the group goes on the live agent (`voice_agent_spec.py elevenlabs` leaves the grouped tools out, and `compare` reports one still on the agent as "detach it on the next sync").
2. **The app runs a group as the one tool its action names.** `GroupedVoiceTool.expand` swaps the call for that tool's name and only that tool's arguments. It does this first thing in the voice controller's `handle`, before the lock check, the connection switch, the approval tier and the card, so each action keeps exactly the approval its tool had:
   - `read`, `free_time` and `add_reminder` run at once
   - every other action shows its card
   
   A call with no action, an unknown action or broken arguments runs nothing. `VoiceToolRequest.parse` and plan steps (`propose_plan`) accept the group too. The old names keep working, so the same app build serves an agent with either set.
3. **First group: `calendar`**, for `read_calendar`, `find_free_time`, `create_calendar_event`, `change_calendar_event`, `delete_calendar_event`, `delete_calendar_events`, `create_reminder`, `change_reminder`, `delete_reminder` and `move_reminders`. The prompt's six calendar bullets became one, and the other prompt lines and tool descriptions that named these tools now name `calendar` and its action.

Why calendar first: it is the largest group of near-identical phone tools, and it is rarely used (6 calls in two months), so a mistake in the merge would reach few conversations. Google and Outlook calendars stay separate tools; online accounts are the next group to consider.

**Order for the live agent.** It changes only on the owner's word (`AGENTS.md`):
1. An app build with this change reaches the phone (TestFlight).
2. On the owner's word: create `calendar`, then detach the ten grouped tools, and apply the changed prompt passages and tool descriptions, logged in `voice-agent/README.md`.
3. Compare with the baseline above over the next conversations: the agent's tool count, prompt size, time to first sound, wrong-tool and `said_cant` counts, and whether calendar requests still run.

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
