# Work handed to Doddy goes through one task door on the server, with a quick and a deep speed

- **Date:** 2026-12-12
- **Decided by:** proposal; the owner said "tak" (go ahead) to building the first two steps (the test set and the server task API). Using it from the voice agent or the app is not decided.
- **Status:** proposed. The server API and the DoddyCore client are in the repo and tested; nothing is deployed, nothing live uses it. On 12 Dec the owner said "do all" to the remaining steps; a voice-agent test branch exists (below), but the deploy, the app wiring and any live ElevenLabs change were not done and still need the owner's separate word.
- **Replaces:** nothing yet. Later it would replace `ask_claude`, `research_now`, `plan_trip`, `hand_over_errand`, `make_document` and `make_something` on the voice agent.

## Why
The main voice agent carries about 100 tools and about 50,000 tokens of definitions and prompt on every turn (measured in December 2026 from the live agent's configuration and analytics; token counts are characters divided by four, so approximate). Around 35 custom tools were ever used. The slow part of a turn is tool work, not the model: `web_search` about 5 s, `ask_claude` about 9.6 s, `hand_over_errand` about 11 s. Six tools do overlapping work in different ways, so the agent has to guess which one fits. What the research found (OpenAI live delegation, LiveKit talker and reasoner, ElevenLabs workflows, Anthropic tool search and tool-writing guidance): keep the live agent small and fast, hand real work to a slower brain behind one door, keep permissions and task state in code, and measure with realistic tasks.

## Decision
1. One server door, `POST /v1/tasks`, for any work that needs looking something up or thinking it through. It is the errand pipeline (encryption, caps, cancel, receipts, retention) with a `speed`.
2. Two speeds. `quick`: a fast model and a small budget, answered while the person waits. `deep`: the errand runner, answered in Messages.
3. The brain only proposes. A result carries `spoken` and up to three typed `proposals` (message, calendar event, reminder, booking, open link). Nothing on the server executes one; the app shows each as its normal approval card (ASK-01 stays in code).
4. The server owns the task's life: id, revision, cancel, duplicate rejection, and whether the user has had the result (`delivery`, set only by the app). A changed request is a new revision and the old result is dropped, so a stale answer is never spoken.
5. Quick tasks are counted apart from errands and capped lower for new accounts (ADR-702 pattern).

## Consequences
- The voice agent can later drop about six tools for one, and a slim front agent becomes possible. That step needs the app to deliver results into a live session. It can: `LiveVoiceLink` (`DoddyApp/Features/Voice/LiveVoiceLink.swift`) has `sendMessage(_:)`, which Doddy answers at once, and `updateContext(_:)`, which it doesn't, and the translator already sends app messages with the `(app)` prefix. Still to check on a device: whether a sent `(app)` message appears as a line the person said in the transcript (the translator filters on the prefix; the task wiring must do the same).
- If the brain is given phone context (calendar gaps, home city, notes), those leave the phone for Anthropic. Today only the user's words and brief do. The privacy policy and App Store answers would need a line first (`docs/OWNER_QUEUE.md`); the API accepts `context` but nothing sends it.
- Cost: a quick task is one cheap model run; a deep task is the same as an errand today. The new caps (40 quick per account per day, 400 per server) are guesses, to be set against real usage.
- Deploying needs migration `052_tasks.sql` (additive; it also widens a CHECK on `server_daily_usage`) and a Render deploy, which waits for the owner's word.

## Evidence
Run on 12 Dec 2026 in `server/messaging` against a local Postgres 16: the whole suite (`node --test --test-concurrency=1 dist/test/*.test.js`) 1470 pass, 0 fail, 0 skipped, including 25 new tests in `test/tasks.test.ts` and 5 in `test/taskEvalCases.test.ts`. The 30-case task test set (`voice-agent/tests/tasks.json`) is only shape-checked; it has not been scored against any model. Not run: any real model (Anthropic), latency or cost, the Swift app (not compiled), the voice agent, any live service.

Voice agent, 12 Dec 2026 (details and ids in `voice-agent/README.md`, "`do_task` test branch"): a branch of the main ElevenLabs agent has a `do_task` tool in place of `research_now`, `plan_trip`, `hand_over_errand` and `ask_claude`. It has 0% traffic and is not merged; main is unchanged. ElevenLabs tests (tools stubbed, LLM-judged, small samples) on the branch head: 88 of 96 attempts passed across the 37 existing and 11 new tests; the 8 failures are one known miss, one test that still names the detached tool, one unsettled routing case (quick versus the instant look-ups for a one-evening plan) and one conversation stopped by ElevenLabs' own prompt-injection guardrail when a result quoted an injection. Consequence for the app wiring: give the agent only the typed `spoken` text and the one question, never the raw page text.
