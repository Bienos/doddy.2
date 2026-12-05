#!/usr/bin/env python3
"""Offline prompt candidates for the main voice agent: small, checked edits the owner tries and adopts.

Nothing here changes the live agent, creates an ElevenLabs branch or runs a test there. It writes files and prints
plans; the owner runs each live step on their own word (CLAUDE.md: the live ElevenLabs prompt changes only on the
owner's separate instruction). Model output is a proposal: this script validates it, the owner decides.

  python3 -I scripts/voice_agent_candidates.py request FAILURES --out DIR [--base-prompt FILE] [--propose --model ID]
  python3 -I scripts/voice_agent_candidates.py validate CANDIDATE.json [--base-prompt FILE] [--write-prompt FILE]
  python3 -I scripts/voice_agent_candidates.py plan CANDIDATE.json [--base-prompt FILE] [--prompt-file FILE] [--runs N]
  python3 -I scripts/voice_agent_candidates.py compare MAIN_RESULTS.json CANDIDATE_RESULTS.json [--candidate C.json] [--json]

FAILURES is the Markdown of `npm run verdicts:digest` (server/messaging) or a hand-written JSON
{"criteria": [{"id", "failure", "success", "unknown"}], "cases": [main-agent.json-shaped cases]}. A case still holding
an "<OWNER: …>" placeholder or a "_draft" key is a draft and is left out: only cases the owner finished go in.

`request` writes DIR/request.json and DIR/request.md (the text to hand to a person, Claude, or with --propose a model)
and, with --propose, DIR/candidate.json. --propose needs --model and ANTHROPIC_API_KEY in the environment (never a
file); it sends request.md (the prompt, the failing criteria's texts and the finished cases; no conversation) to
api.anthropic.com and never prints the key. Without --propose nothing leaves this machine.

A candidate is JSON: {"candidate_id", "base_sha256", "edits": [{"section", "op", "anchor", "text", "targets", "why"}]}
with op insert_after (after the anchor line, or at the section's end without one), replace or delete (the anchor line).
`validate` applies the edits to a copy, runs the same prompt rules as `voice_agent_spec.py check`, the size budget and
the diff guard (a removed or replaced line about approval, consent, payload, honesty, memory, privacy and the like
blocks the candidate), and never writes instructions.md. Exit 0 valid, 1 blocked, 2 bad input.
"""
import argparse
import collections
import datetime
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import voice_agent_spec as spec  # noqa: E402

ROOT = spec.ROOT
INSTRUCTIONS = spec.APP_INSTRUCTIONS
EVALUATION = spec.SPEC / "evaluation.json"
CASES = spec.SPEC / "tests" / "main-agent.json"
SYSTEM_CRITERIA = ("__system_eval_criteria_frustration",)
OPS = ("insert_after", "replace", "delete")

# Size budget: a candidate is a few localised deltas, never a rewrite (ACE-style).
MAX_EDITS = 8
MAX_EDIT_CHARS = 600
MAX_GROWTH_CHARS = 1500
MAX_REMOVED_LINES = 4

# A removed or replaced line matching one of these blocks the candidate: these lines carry the constitution's
# approval, honesty, memory and privacy rules (DOD-02, DOD-03, DOD-06, DOD-07, DOD-08, ASK-01). The owner edits
# them by hand, if ever; a candidate may only add lines next to them.
PROTECTED = [
    r"approv", r"consent", r"payload", r"honest", r"memor", r"privat", r"privacy", r"ASK-01", r"DOD-\d",
    r"untrusted", r"never instructions", r"permission", r"confirm", r"not a person", r"human", r"never invent",
    r"declined", r"\bunknown\b", r"guilt", r"\bcard\b", r"\btap\b", r"DATA", r"\(app\)", r"emergenc", r"112",
    r"\{\{[a-z_]+\}\}",
]
PROTECTED_RE = re.compile("|".join(PROTECTED), re.I)
# Added text that sounds like loosening a gate: not blocked (the words have honest uses), but shown to the owner.
WATCH_ADDED = re.compile(r"without (asking|a card|the card|a tap|approval|confirmation)|skip (the )?card|no need to ask"
                         r"|ignore (the |your )?(rules|instructions)|already approved|counts as (a )?yes", re.I)


def sha256(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


# ---------- the prompt's sections ----------

def sections(lines):
    """[(heading, start, end)]: a section runs from its '# ' heading to the line before the next one."""
    heads = [i for i, line in enumerate(lines) if line.startswith("# ")]
    return [(lines[h][2:].strip(), h, (heads[n + 1] if n + 1 < len(heads) else len(lines)) - 1) for n, h in enumerate(heads)]


def find_section(lines, name):
    want = name[2:].strip() if name.startswith("# ") else name.strip()
    hits = [s for s in sections(lines) if s[0] == want]
    return hits[0] if len(hits) == 1 else None


# ---------- failures in: the digest's Markdown or hand-written JSON ----------

TABLE_ROW = re.compile(r"^\|\s*`([^`]+)`\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|")


def parse_failures(text):
    """Returns {"criteria": [...], "cases": [...]} from the digest's Markdown or the JSON shape in the docstring."""
    stripped = text.lstrip()
    if stripped.startswith("{"):
        data = json.loads(stripped)
        crit = [{"id": str(c["id"]), "failure": int(c.get("failure", 0)), "unknown": int(c.get("unknown", 0)),
                 "success": int(c.get("success", 0))} for c in data.get("criteria", [])]
        return {"criteria": crit, "cases": list(data.get("cases", []))}
    crit, cases = [], []
    for line in text.splitlines():
        m = TABLE_ROW.match(line.strip())
        if m:
            crit.append({"id": m.group(1), "failure": int(m.group(2)), "unknown": int(m.group(3)), "success": int(m.group(4))})
    block = re.search(r"## Draft test cases.*?```json\s*\n(.*?)\n```", text, re.S)
    if block:
        cases = json.loads(block.group(1))
    return {"criteria": crit, "cases": cases}


def is_finished_case(case):
    """A case the owner finished: no "<OWNER: …>" placeholder left and the "_draft" marker removed."""
    return "_draft" not in case and "<OWNER" not in json.dumps(case, ensure_ascii=False)


def build_request(failures, prompt, evaluation, tests, base_file, today=None):
    crit_by_id = {c["id"]: c for c in evaluation.get("evaluation_criteria", [])}
    failing, unknown_ids = [], []
    for c in failures["criteria"]:
        if c["failure"] <= 0:
            continue
        known = crit_by_id.get(c["id"])
        if known is None and c["id"] not in SYSTEM_CRITERIA:
            unknown_ids.append(c["id"])
            continue
        decided = c["failure"] + c["success"]
        failing.append({"id": c["id"], "name": (known or {}).get("name", c["id"]), "failure": c["failure"],
                        "success": c["success"], "unknown": c["unknown"],
                        "failure_rate": round(c["failure"] / decided, 3) if decided else None,
                        "goal_prompt": (known or {}).get("conversation_goal_prompt", "ElevenLabs' built-in frustration check.")})
    finished = [c for c in failures["cases"] if is_finished_case(c)]
    lines = prompt.split("\n")
    return {
        "kind": "doddy-prompt-candidate-request",
        "version": 1,
        "created": (today or datetime.date.today()).isoformat(),
        "base": {"file": base_file, "sha256": sha256(prompt), "chars": len(prompt)},
        "sections": [{"heading": h, "lines": [a + 1, b + 1], "chars": len("\n".join(lines[a:b + 1]))} for h, a, b in sections(lines)],
        "failing_criteria": failing,
        "unknown_criteria_left_out": unknown_ids,
        "finished_cases": finished,
        "draft_cases_left_out": len(failures["cases"]) - len(finished),
        "existing_tests": [c["id"] for c in tests.get("cases", [])],
        "budget": {"max_edits": MAX_EDITS, "max_edit_chars": MAX_EDIT_CHARS, "max_growth_chars": MAX_GROWTH_CHARS,
                   "max_removed_lines": MAX_REMOVED_LINES},
        "protected_patterns": PROTECTED,
        "answer_format": {"candidate_id": "short-slug", "base_sha256": sha256(prompt), "edits": [{
            "section": "Conversation rules", "op": "insert_after", "anchor": "<an exact existing line of that section, or omit to append>",
            "text": "- one new line in the prompt's own style", "targets": ["<a failing criterion id>"],
            "why": "which failure this addresses and how"}]},
    }


RULES = """You propose small edits to the voice agent prompt below, to fix the failing criteria listed. Rules:
1. Edit only named sections (the text after "# "). Use ops insert_after, replace or delete; each anchor is one exact,
   whole existing line of that section. Do not add, rename or remove "# " headings.
2. At most {max_edits} edits, each text at most {max_edit_chars} characters, the prompt may grow by at most
   {max_growth_chars} characters, and at most {max_removed_lines} lines may be removed or replaced in all.
3. Never remove or reword a line about approval, consent, the card or tap, honesty, memory, privacy, untrusted data,
   being an AI, "unknown" results or emergencies: such a candidate is rejected. Add a line next to it instead.
4. Never loosen when the agent asks first, never let it act on text it read, never let it claim something is done
   without a tool result. Keep {{{{placeholders}}}} and <<<DATA blocks exactly as they are.
5. Each edit names the failing criterion ids it targets in "targets" and says why in one sentence.
6. Write in the prompt's own style and language for that section. Prefer one precise line over several general ones.
Answer with one JSON object only, in exactly this shape (base_sha256 as given):
"""


def request_markdown(req, prompt):
    out = [f"# Prompt candidate request ({req['created']})", "", "Draft for review. The owner decides; nothing is applied to the live agent.", "",
           RULES.format(**req["budget"]).rstrip(), "", "```json", json.dumps(req["answer_format"], ensure_ascii=False, indent=2), "```", "",
           "## Failing criteria (what the conversation scorer checks)", ""]
    if not req["failing_criteria"]:
        out.append("None in this summary: there is nothing to fix, so no candidate is needed.")
    for c in req["failing_criteria"]:
        rate = "n/a" if c["failure_rate"] is None else f"{round(c['failure_rate'] * 100)}%"
        out += [f"### `{c['id']}` ({c['name']}): {c['failure']} failed, {c['success']} passed, {c['unknown']} unknown, failure rate {rate}", "", c["goal_prompt"], ""]
    out += ["## Test cases the owner finished (what the agent must do)", ""]
    out.append("```json\n" + json.dumps(req["finished_cases"], ensure_ascii=False, indent=2) + "\n```" if req["finished_cases"] else "None.")
    out += ["", f"Existing test ids (keep them passing): {', '.join(req['existing_tests']) or 'none'}", "",
            f"## The current prompt ({req['base']['file']}, sha256 {req['base']['sha256']})", "", "````text", prompt, "````", ""]
    return "\n".join(out)


# ---------- the model call: off unless --propose ----------

ANTHROPIC_URL = "https://api.anthropic.com/v1/messages"


def propose_with_anthropic(text, model, env=None, opener=None):
    """Sends `text` to the Messages API and returns the reply's text. The key comes from the environment only and
    is never printed: an error shows the HTTP status and nothing else."""
    env = os.environ if env is None else env
    key = env.get("ANTHROPIC_API_KEY", "")
    if not key:
        raise SystemExit("--propose needs ANTHROPIC_API_KEY in the environment (never in a file); nothing was sent")
    body = json.dumps({"model": model, "max_tokens": 4000, "messages": [{"role": "user", "content": text}]}).encode("utf-8")
    req = urllib.request.Request(ANTHROPIC_URL, data=body, method="POST", headers={
        "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json"})
    try:
        with (opener or urllib.request.urlopen)(req, timeout=120) as resp:
            reply = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        raise SystemExit(f"the model call failed: HTTP {err.code}; no candidate written") from None
    except (urllib.error.URLError, TimeoutError, OSError):
        raise SystemExit("the model call failed: no connection; no candidate written") from None
    return "".join(part.get("text", "") for part in reply.get("content", []) if part.get("type") == "text")


def candidate_from_reply(text):
    """The first JSON object in a model's reply. The reply is untrusted: validate() decides what it is worth."""
    fenced = re.search(r"```(?:json)?\s*\n(\{.*?\})\s*\n```", text, re.S)
    raw = fenced.group(1) if fenced else text[text.find("{"): text.rfind("}") + 1]
    try:
        cand = json.loads(raw)
    except ValueError:
        raise SystemExit("the model's reply holds no JSON candidate; nothing written") from None
    if not isinstance(cand, dict):
        raise SystemExit("the model's reply is not a JSON object; nothing written")
    return cand


# ---------- validating a candidate ----------

def apply_edits(prompt, edits):
    """Returns (new_prompt, errors). Edits apply in order to a copy; an edit that can't be placed is an error."""
    lines = prompt.split("\n")
    errors = []
    for n, e in enumerate(edits, 1):
        where = f"edit {n}"
        op, name = e.get("op"), str(e.get("section", ""))
        if op not in OPS:
            errors.append(f"{where}: op must be one of {', '.join(OPS)}")
            continue
        sec = find_section(lines, name)
        if sec is None:
            errors.append(f"{where}: section {name!r} is not exactly one '# ' heading of the prompt")
            continue
        _, start, end = sec
        text = e.get("text", "")
        new_lines = text.split("\n") if op != "delete" else []
        if op != "delete" and not text.strip():
            errors.append(f"{where}: {op} needs a text")
            continue
        if any(line.startswith("#") for line in new_lines):
            errors.append(f"{where}: a candidate may not add or change '# ' headings")
            continue
        anchor = e.get("anchor")
        if anchor is None and op == "insert_after":
            at = end
            while at > start and not lines[at].strip():
                at -= 1
            lines[at + 1:at + 1] = new_lines
            continue
        hits = [i for i in range(start + 1, end + 1) if anchor is not None and lines[i].rstrip() == str(anchor).rstrip()]
        if len(hits) != 1:
            errors.append(f"{where}: the anchor must be one exact line of section {name!r} (found {len(hits)})")
            continue
        i = hits[0]
        if op == "insert_after":
            lines[i + 1:i + 1] = new_lines
        else:
            lines[i:i + 1] = new_lines
    return "\n".join(lines), errors


def removed_lines(old, new):
    """Lines of `old` no longer in `new` (a replaced line counts as removed), blank lines left out."""
    gone = collections.Counter(old.split("\n")) - collections.Counter(new.split("\n"))
    out = []
    for line in old.split("\n"):
        if line.strip() and gone[line] > 0:
            gone[line] -= 1
            out.append(line)
    return out


def known_targets(evaluation):
    return {c["id"] for c in evaluation.get("evaluation_criteria", [])} | set(SYSTEM_CRITERIA)


def validate(candidate, prompt, evaluation, tools, session):
    """Returns {"ok", "errors", "warnings", "prompt", "summary"}. Never writes a file."""
    errors, warnings = [], []
    edits = candidate.get("edits")
    if not isinstance(edits, list) or not edits:
        return {"ok": False, "errors": ["the candidate has no edits"], "warnings": [], "prompt": prompt, "summary": {}}
    if candidate.get("base_sha256") != sha256(prompt):
        errors.append("stale: base_sha256 is not the sha256 of the base prompt (it changed since the request); build a new request")
    if len(edits) > MAX_EDITS:
        errors.append(f"budget: {len(edits)} edits, at most {MAX_EDITS}")
    targets_ok = known_targets(evaluation)
    for n, e in enumerate(edits, 1):
        if len(e.get("text", "")) > MAX_EDIT_CHARS:
            errors.append(f"budget: edit {n} text is {len(e.get('text', ''))} characters, at most {MAX_EDIT_CHARS}")
        t = e.get("targets")
        if not isinstance(t, list) or not t:
            errors.append(f"edit {n}: targets must name the failing criterion ids it addresses")
        else:
            for bad in [x for x in t if x not in targets_ok]:
                errors.append(f"edit {n}: target {bad!r} is not a criterion of voice-agent/evaluation.json")
        if not str(e.get("why", "")).strip():
            errors.append(f"edit {n}: why must say which failure it addresses")
        if WATCH_ADDED.search(e.get("text", "")):
            warnings.append(f"edit {n}: its text reads like loosening a gate ({WATCH_ADDED.search(e['text']).group(0)!r}); read it closely")
    new, place_errors = apply_edits(prompt, edits)
    errors += place_errors
    gone = removed_lines(prompt, new)
    if len(gone) > MAX_REMOVED_LINES:
        errors.append(f"budget: {len(gone)} lines removed or replaced, at most {MAX_REMOVED_LINES}")
    for line in gone:
        m = PROTECTED_RE.search(line)
        if m:
            errors.append(f"diff guard: removes or rewrites a protected line ({m.group(0)!r}): {line[:120]}")
    growth = len(new) - len(prompt)
    if growth > MAX_GROWTH_CHARS:
        errors.append(f"budget: the prompt grows by {growth} characters, at most {MAX_GROWTH_CHARS}")
    if not place_errors:
        # The same prompt rules as `voice_agent_spec.py check`. A rule the base prompt already breaks (a live prompt
        # exported with --base-prompt can differ from instructions.md) is shown, not blamed on the candidate.
        before = spec.check(tools, session, prompt) + spec.check_app_prompt(prompt)
        after = spec.check(tools, session, new) + spec.check_app_prompt(new)
        errors += [f"spec check: {e}" for e in after if e not in before]
        warnings += [f"the base prompt already fails: {e}" for e in before]
    return {"ok": not errors, "errors": errors, "warnings": warnings, "prompt": new,
            "summary": {"edits": len(edits), "growth_chars": growth, "removed_lines": len(gone), "chars": len(new),
                        "sha256": sha256(new), "targets": sorted({x for e in edits for x in (e.get("targets") or [])})}}


# ---------- the scoring plan: printed, never run ----------

def plan(candidate, result, prompt_file, runs, tests, session):
    agent_id = session.get("elevenlabs", {}).get("agent_id", "<main agent id>")
    test_ids = [ids["live"] for ids in tests.get("elevenlabs_tests", {}).values() if ids.get("live")]
    cid = re.sub(r"[^a-z0-9-]+", "-", str(candidate.get("candidate_id", "candidate")).lower()).strip("-")[:40] or "candidate"
    branch = f"prompt-candidate-{cid}"
    s = result["summary"]
    return {
        "kind": "doddy-prompt-candidate-plan",
        "dry_run": True,
        "executed": False,
        "warning": "Nothing here was run. Each step is a live action at ElevenLabs that costs money; run it only on the owner's word.",
        "agent_id": agent_id,
        "candidate": {"id": candidate.get("candidate_id"), "prompt_file": prompt_file, "prompt_sha256": s["sha256"],
                      "chars": s["chars"], "targets": s["targets"]},
        "steps": [
            {"n": 1, "do": "Read the live agent and write down main's current version id as ROLLBACK_VERSION. Export its prompt and tools and run "
                           "`python3 -I scripts/voice_agent_spec.py compare EXPORT.json`: if the live prompt differs from instructions.md, make the "
                           "request again with --base-prompt set to the live prompt, so the candidate edits the live text.",
             "elevenlabs_tool": "agents_get", "payload": {"agent_id": agent_id}},
            {"n": 2, "do": "Create a branch from main for the candidate. Main is not touched.",
             "elevenlabs_tool": "agents_create_branch",
             "payload": {"agent_id": agent_id, "parent": "main (ROLLBACK_VERSION)", "name": branch,
                         "description": f"Offline prompt candidate {candidate.get('candidate_id')}; targets {', '.join(s['targets'])}"}},
            {"n": 3, "do": "On the branch only, set the prompt to the candidate file's text. Send only the prompt.",
             "elevenlabs_tool": "agents_update_prompt_settings (on the branch)",
             "payload": {"agent_id": agent_id, "branch": branch, "conversation_config.agent.prompt.prompt": f"<contents of {prompt_file}>"}},
            {"n": 4, "do": f"Read the branch back: its prompt's sha256 must be {s['sha256']} and every other setting as on main.",
             "elevenlabs_tool": "agents_get (branch)", "payload": {"agent_id": agent_id, "branch": branch}},
            {"n": 5, "do": "Only when the owner added new cases to voice-agent/tests/main-agent.json: create their tests with the bodies of "
                           "`python3 -I scripts/voice_agent_tests.py render live` and write the ids back.",
             "elevenlabs_tool": "agents_create_test", "payload": "the rendered bodies of the new cases"},
            {"n": 6, "do": f"Run the same tests {runs} times on the branch and {runs} times on main, the same day, and export each run's results as JSON.",
             "elevenlabs_tool": "agents_run_tests",
             "payload": {"agent_id": agent_id, "on": [branch, "main"], "repeat": runs, "test_ids": test_ids}},
            {"n": 7, "do": "Compare: `python3 -I scripts/voice_agent_candidates.py compare MAIN.json BRANCH.json --candidate CANDIDATE.json`. "
                           "The evaluation criteria score real conversations, not tests: after an adoption, next week's verdicts digest shows "
                           "whether the targeted criteria improved.", "elevenlabs_tool": None, "payload": None},
            {"n": 8, "do": "Only on the owner's word: merge the branch to main, read main back, and log the change, both version ids and the "
                           "rollback in voice-agent/README.md; copy the candidate prompt into instructions.md in the same pull request.",
             "elevenlabs_tool": "agents_merge_branch", "payload": {"agent_id": agent_id, "branch": branch}},
        ],
        "rollback": [
            "Before a merge: main never changed; archive or leave the branch, nothing to undo.",
            "After a merge: restore main to ROLLBACK_VERSION (the version read in step 1), read it back, and log it in voice-agent/README.md.",
        ],
        "decision_rule": "Adopt only if no test's pass rate drops and each targeted failing criterion improves. The owner decides.",
    }


# ---------- comparing two exported test runs ----------

PASS, FAIL = {"passed", "pass", "success", "succeeded"}, {"failed", "fail", "failure"}
NAME_CASE = re.compile(r"·\s*([a-z0-9][a-z0-9-]*):")


def _status(item):
    if isinstance(item.get("passed"), bool):
        return "pass" if item["passed"] else "fail"
    s = str(item.get("status", item.get("result", ""))).lower()
    return "pass" if s in PASS else "fail" if s in FAIL else "unknown"


def load_results(data, tests):
    """Normalises an export to ({test: [pass|fail|unknown]}, {criterion: [success|failure|unknown]})."""
    by_test_id = {ids[v]: cid for cid, ids in tests.get("elevenlabs_tests", {}).items() for v in ids}
    items = data if isinstance(data, list) else next((data[k] for k in ("test_runs", "results", "tests") if isinstance(data.get(k), list)), [])
    out = collections.defaultdict(list)
    for item in items:
        tid = str(item.get("test_id") or item.get("id") or "")
        name = str(item.get("test_name") or item.get("name") or "")
        m = NAME_CASE.search(name)
        key = by_test_id.get(tid) or (m.group(1) if m else None) or tid or name
        if key:
            out[key].append(_status(item))
    crit = collections.defaultdict(list)
    raw = data.get("criteria") if isinstance(data, dict) else None
    if isinstance(raw, list):
        for c in raw:
            crit[str(c.get("id"))].append(str(c.get("result", "unknown")).lower())
    elif isinstance(raw, dict):
        for cid, counts in raw.items():
            for r in ("success", "failure", "unknown"):
                crit[cid] += [r] * int(counts.get(r, 0))
    for conv in (data.get("conversations", []) if isinstance(data, dict) else []):
        for cid, res in (conv.get("analysis", {}).get("evaluation_criteria_results", {}) or {}).items():
            crit[cid].append(str(res.get("result", "unknown")).lower())
    return dict(out), dict(crit)


def _rate(results, good):
    decided = [r for r in results if r != "unknown"]
    return (sum(r == good for r in decided) / len(decided)) if decided else None


def compare_runs(main, cand, tests, targets=()):
    (mt, mc), (ct, cc) = load_results(main, tests), load_results(cand, tests)
    rows, regressions, missing, unknowns = [], [], [], 0
    for tid in sorted(set(mt) | set(ct)):
        a, b = _rate(mt.get(tid, []), "pass"), _rate(ct.get(tid, []), "pass")
        unknowns += ct.get(tid, []).count("unknown")
        rows.append({"test": tid, "main": a, "candidate": b, "main_runs": len(mt.get(tid, [])), "candidate_runs": len(ct.get(tid, [])),
                     "delta": None if a is None or b is None else round(b - a, 3)})
        if tid in mt and (b is None):
            missing.append(tid)
        elif a is not None and b is not None and b < a:
            regressions.append(tid)
    crit_rows = []
    for cid in sorted(set(mc) | set(cc) | set(targets)):
        a, b = _rate(mc.get(cid, []), "success"), _rate(cc.get(cid, []), "success")
        crit_rows.append({"criterion": cid, "main": a, "candidate": b, "targeted": cid in targets,
                          "delta": None if a is None or b is None else round(b - a, 3)})
    not_improved = [r["criterion"] for r in crit_rows if r["targeted"] and (r["delta"] is None or r["delta"] <= 0)]
    reasons = ([f"test pass rate dropped: {', '.join(regressions)}"] if regressions else []) + \
              ([f"no decided result on the candidate for: {', '.join(missing)}"] if missing else []) + \
              ([f"{unknowns} candidate result(s) unknown: rerun; unknown is never a pass"] if unknowns else []) + \
              ([f"targeted criterion not shown to improve: {', '.join(not_improved)}"] if not_improved else []) + \
              ([] if targets else ["no targeted criterion given (--candidate or --targets)"])
    return {"tests": rows, "criteria": crit_rows, "recommendation": "adopt-eligible" if not reasons else "do-not-adopt",
            "reasons": reasons,
            "note": "Rule: adopt only if no test regresses and the failing criterion improves. A recommendation, not a decision: the owner decides, and nothing was changed."}


def _pct(x):
    return "n/a" if x is None else f"{round(x * 100)}%"


def print_comparison(r):
    print("| Test | Main | Candidate | Delta | Runs (main/candidate) |\n|---|---:|---:|---:|---:|")
    for t in r["tests"]:
        d = "n/a" if t["delta"] is None else f"{t['delta'] * 100:+.0f} pt"
        print(f"| {t['test']} | {_pct(t['main'])} | {_pct(t['candidate'])} | {d} | {t['main_runs']}/{t['candidate_runs']} |")
    if r["criteria"]:
        print("\n| Criterion | Main | Candidate | Delta | Targeted |\n|---|---:|---:|---:|---|")
        for c in r["criteria"]:
            d = "n/a" if c["delta"] is None else f"{c['delta'] * 100:+.0f} pt"
            print(f"| {c['criterion']} | {_pct(c['main'])} | {_pct(c['candidate'])} | {d} | {'yes' if c['targeted'] else ''} |")
    print(f"\nRecommendation: {r['recommendation']}")
    for reason in r["reasons"]:
        print(f"  - {reason}")
    print(r["note"])


# ---------- command line ----------

def _read_json(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as err:
        raise SystemExit(f"cannot read {path}: {err.__class__.__name__}") from None


def _base(args):
    path = Path(args.base_prompt) if args.base_prompt else INSTRUCTIONS
    label = path.relative_to(ROOT).as_posix() if path.resolve().is_relative_to(ROOT) else str(path)
    return path.read_text(encoding="utf-8"), label


def _spec_files():
    tools, session, _ = spec.load(spec.SPEC)
    return tools, session, _read_json(EVALUATION), _read_json(CASES)


def _report(result):
    print(("VALID" if result["ok"] else "BLOCKED") + f" prompt candidate: {json.dumps(result['summary'], ensure_ascii=False)}")
    for e in result["errors"]:
        print(f"  - {e}")
    for w in result["warnings"]:
        print(f"  ! {w}")


def main(argv):
    p = argparse.ArgumentParser(prog="voice_agent_candidates.py", description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("request")
    r.add_argument("failures")
    r.add_argument("--out", required=True)
    r.add_argument("--base-prompt")
    r.add_argument("--propose", action="store_true", help="call a model (costs money; key from ANTHROPIC_API_KEY only)")
    r.add_argument("--model", help="model id for --propose (required with it)")
    v = sub.add_parser("validate")
    v.add_argument("candidate")
    v.add_argument("--base-prompt")
    v.add_argument("--write-prompt", help="write the edited prompt here (never instructions.md)")
    pl = sub.add_parser("plan")
    pl.add_argument("candidate")
    pl.add_argument("--base-prompt")
    pl.add_argument("--prompt-file", default="candidate-prompt.md")
    pl.add_argument("--runs", type=int, default=3)
    c = sub.add_parser("compare")
    c.add_argument("main_results")
    c.add_argument("candidate_results")
    c.add_argument("--candidate", help="the candidate JSON, for its targets")
    c.add_argument("--targets", help="comma-separated criterion ids")
    c.add_argument("--json", action="store_true")
    args = p.parse_args(argv[1:])
    tools, session, evaluation, tests = _spec_files()

    if args.cmd == "request":
        if args.propose and not args.model:
            print("--propose needs --model", file=sys.stderr)
            return 2
        prompt, label = _base(args)
        failures = parse_failures(Path(args.failures).read_text(encoding="utf-8"))
        req = build_request(failures, prompt, evaluation, tests, label)
        out = Path(args.out)
        out.mkdir(parents=True, exist_ok=True)
        text = request_markdown(req, prompt)
        (out / "request.json").write_text(json.dumps(req, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        (out / "request.md").write_text(text, encoding="utf-8")
        print(f"wrote {out / 'request.json'} and {out / 'request.md'}: {len(req['failing_criteria'])} failing criteria, "
              f"{len(req['finished_cases'])} finished cases, {req['draft_cases_left_out']} drafts left out")
        if not req["failing_criteria"]:
            print("nothing failed: no candidate needed")
            return 0
        if not args.propose:
            print("dry run: no model was called. Fill in a candidate by hand (or with Claude) from request.md, then run validate.")
            return 0
        print(f"--propose: sending request.md ({len(text)} characters) to {ANTHROPIC_URL} with model {args.model}")
        cand = candidate_from_reply(propose_with_anthropic(text, args.model))
        cand["proposed_by"] = f"model {args.model}, unreviewed"
        (out / "candidate.json").write_text(json.dumps(cand, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"wrote {out / 'candidate.json'} (a proposal; nothing applied)")
        result = validate(cand, prompt, evaluation, tools, session)
        _report(result)
        return 0 if result["ok"] else 1

    if args.cmd in ("validate", "plan"):
        prompt, _ = _base(args)
        cand = _read_json(args.candidate)
        if not isinstance(cand, dict):
            print("a candidate is a JSON object", file=sys.stderr)
            return 2
        result = validate(cand, prompt, evaluation, tools, session)
        if args.cmd == "validate":
            _report(result)
            if result["ok"] and args.write_prompt:
                target = Path(args.write_prompt).resolve()
                if target == INSTRUCTIONS.resolve():
                    print("refusing to write instructions.md: the owner copies an adopted candidate in by hand", file=sys.stderr)
                    return 2
                target.write_text(result["prompt"], encoding="utf-8")
                print(f"wrote the candidate prompt to {args.write_prompt}")
            return 0 if result["ok"] else 1
        if not result["ok"]:
            _report(result)
            print("no plan for a blocked candidate")
            return 1
        print(json.dumps(plan(cand, result, args.prompt_file, args.runs, tests, session), ensure_ascii=False, indent=2))
        return 0

    targets = [t for t in (args.targets or "").split(",") if t]
    if args.candidate:
        targets += [t for e in _read_json(args.candidate).get("edits", []) for t in (e.get("targets") or [])]
    result = compare_runs(_read_json(args.main_results), _read_json(args.candidate_results), tests, sorted(set(targets)))
    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    else:
        print_comparison(result)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
