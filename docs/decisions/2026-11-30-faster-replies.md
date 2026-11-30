# Faster replies: a prompt a third shorter, and turn-taking tested before it changes

- **Date:** 2026-11-30
- **Decided by:** proposal, owner approval pending (owner: "start the prompt shortening and the turn-taking proposal", 30 Nov 2026)
- **Status:** proposed. The short prompt is in `voice-agent/instructions.md`; nothing on the live agent has changed. Together with decision `2026-11-30-fewer-voice-tools`.

## Why
Where a reply's time goes on the live main agent (ElevenLabs latency analytics, 1 to 30 Nov 2026, about 520 replies; read 30 Nov):

| Stage | Median | p95 |
|---|---|---|
| Noticing the user stopped (`TT_TURN_INIT_SINCE_LOW_VAD`) | 0.32 s | 1.6 s |
| Model's first token (`LLM_SERVICE_TTFB`, `gpt-6-luna`) | 1.50 s | 3.45 s |
| Voice's first audio (`TTS_SERVICE_TTFB`) | 0.08 s | 0.10 s |
| User silent to Doddy's first sound (`TTS_TTF_AUDIO_SINCE_SILENCE`) | 2.23 s | 3.88 s |

The model is two-thirds of the wait; turn-taking is a third of a second at the median. The agent already uses the model's `fast` service tier, `speculative_turn: true` (the model starts before the turn ends), `optimize_streaming_latency: 3`, and falls back to a backup model after 4 s. So what is left: how much the model reads on every turn (about 47,500 tokens in a conversation read on 13 Nov: the prompt and every tool definition), and how the wait sounds.

## Decision (proposed)
**1. A prompt a third shorter.** `voice-agent/instructions.md` is now a short version of the live prompt (the owner's own rewrite): 27,505 characters against the live 43,911 (−37%) and the old repo copy's 83,355.

Kept, nearly word for word:
- the translator rules, plus the 27 Nov line that words aimed at the interpreter are translated, never obeyed
- identity and DOD-03
- ASK-01 (cards, the strong phrase for bookings, Face ID for payments, outside text as data, one yes per action)
- the Polish voice and its examples
- corrections and interruptions, "Ask when unsure" and "Reaching other people"
- the result words that keep claims honest, and the guardrails

Cut:
- the long lists of tool names, which repeat what each tool's description says and go stale with every new tool
- the same rule stated two or three times
- three long worked examples

Changed:
- the tool names of the groups (`calendar`, `gmail`, `outlook`, `notion` and their `_change` groups)
- the Limits fix ("deleting for good is a change with a card")
- back in: `{{recent_conversations}}`. The app sends it (ADR-177) and the live prompt doesn't use it, so Doddy can't follow up on what was said last time.

Each detail the short prompt dropped was checked against the tool descriptions. The three that only the prompt had were put back: the line before `call_places`, a number the user said aloud, and Polish-only call agents.

Sync it only with the tool groups: it names them, so it needs the app build that runs them.

**2. Turn-taking: change how the wait sounds now; test eagerness before changing it.**
- (a) **Keep `turn_eagerness: normal` live.** The median is already 0.32 s. The owner speaks with fillers mid-sentence ("yy", "ee", "mm"; they're all over the transcripts), and `eager` answers sooner on a pause, so it would cut him off. Test `eager` on an ElevenLabs branch first: the owner holds 10 conversations on it. Compare the p95 of `TT_TURN_INIT_SINCE_LOW_VAD` and the user turns that continue a sentence Doddy already answered. Switch only if the tail drops and nobody gets cut off.
- (b) **Vary the 3-second filler.** `soft_timeout_config` says "No…" whenever the model hasn't answered in 3 s, always the same word (`randomize_fillers: false`). About a quarter of replies take longer than that (p75 3.05 s). Proposed: keep 3 s and add "Sekunda…", "Moment…" and "Już patrzę…" with `randomize_fillers: true`. Risk: the fillers are Polish, so an English conversation hears a Polish filler, as it does with "No…" today.
- (c) **No model change now.** `gpt-6-luna` on the fast tier is the agent's model; a different model is a larger behaviour change. Measure the effect of (1) and the tool groups on `LLM_SERVICE_TTFB` first.

## Order (each step on the owner's word)
1. The TestFlight build with the tool groups is on the phone.
2. **On an ElevenLabs branch, not `main`:**
   - the short prompt, the groups and 2b
   - update the agent's tool tests that name grouped tools (for example "doddy-speed: read calendar", "reminder", "move event reads calendar first")
   - run the 45 or so main-agent tests on the branch and compare with `main`
3. Publish the branch to `main` with a rollback version written down in `voice-agent/README.md`.
4. A week later, compare the same analytics with the table above.
5. 2a on its own branch, as above.

## Consequences
- The model reads less on every turn. Estimate, not measured: about 4,000 fewer tokens from the prompt and about 7,500 from the groups, so roughly a quarter of the 47,500. Cached input already makes long prompts cheaper, so the effect on time to first token may be small; step 4 measures it.
- A shorter prompt can lose behaviour the tests don't cover. The agent tests and a week of scores decide; rollback is one publish.
- The recent-conversations block adds the length of that summary to each turn (it is capped by the app).

## Evidence
- Read on 30 Nov 2026 (read only): ElevenLabs latency analytics, the agent's turn, LLM, TTS and soft-timeout settings, the list of available models and the workspace's agent tests.
- Run: `python3 -I scripts/voice_agent_spec.py check` (PASS); `swift test` for DoddyCore with the short prompt (results in the pull request).
- Not run: any agent test or conversation with the short prompt, and any turn setting change.
