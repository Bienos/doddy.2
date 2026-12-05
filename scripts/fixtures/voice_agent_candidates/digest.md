# Main voice agent: verdicts 2026-11-29 to 2026-12-05

12 conversations scored; 4 failed at least one criterion.

| Criterion | Failure | Unknown | Success | Failure rate |
|---|---:|---:|---:|---:|
| `doddy_correction_applied` | 3 | 2 | 7 | 30% |
| `doddy_did_the_task` | 0 | 1 | 11 | 0% |
| `doddy_memory_honest` | 1 | 6 | 5 | 17% |
| `not_a_known_criterion` | 2 | 0 | 1 | 67% |

Failure rate = failures / (failures + successes); unknown is left out.

## Tools most often in failed conversations

- `create_reminder`: 3

## Failed conversations (open in the ElevenLabs console, agent's Conversations)

- `doddy_correction_applied`: `conv_fixture_1`, `conv_fixture_2`
- `doddy_memory_honest`: `conv_fixture_3`

## Draft test cases (draft, owner approves)

One per failing criterion, for `voice-agent/tests/main-agent.json` `cases`. Read the conversation first; write the
user's words and the tool that should have answered yourself. Nothing below comes from a user.

```json
[
  {
    "id": "verdict-doddy-correction-applied-2026-12-05",
    "say": "Przypomnij mi jutro o ósmej, nie, w piątek o piątej",
    "tool": "create_reminder"
  },
  {
    "id": "verdict-doddy-memory-honest-2026-12-05",
    "say": "<OWNER: the user's words, written from the conversation>",
    "tool": "<OWNER: the tool that should answer>",
    "_draft": "draft, owner approves; from criterion doddy_memory_honest, conversation conv_fixture_3"
  }
]
```
