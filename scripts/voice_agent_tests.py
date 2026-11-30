#!/usr/bin/env python3
"""The main voice agent's routing tests, kept in voice-agent/tests/main-agent.json (owner, 30 Nov 2026).

`check` makes sure every case names a tool that exists and says what it expects. `render live` and `render groups
IDS.json` print the ElevenLabs test bodies (agents_create_test) for the agent as it is today and for the agent with the
tool groups: a case that names a grouped tool checks the group and its action. IDS.json maps tool names to ElevenLabs
tool ids for tools that aren't synced yet (the groups); every other id comes from tools.json. Nothing here talks to
ElevenLabs: the tests are created and run with the ElevenLabs tools, and their ids are written back into the JSON.
"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CASES = ROOT / "voice-agent" / "tests" / "main-agent.json"
TOOLS = ROOT / "voice-agent" / "tools.json"
VARIANTS = ("live", "groups")


def load():
    return json.loads(CASES.read_text(encoding="utf-8")), json.loads(TOOLS.read_text(encoding="utf-8"))


def check(cases, tools):
    errors = []
    names = {t["name"]: t for t in tools["tools"]}
    seen = set()
    for case in cases["cases"]:
        cid = case.get("id", "?")
        if cid in seen:
            errors.append(f"case {cid}: id used twice")
        seen.add(cid)
        if not case.get("say"):
            errors.append(f"case {cid}: no 'say'")
        kinds = [k for k in ("tool", "not_tool", "reply") if k in case]
        if len(kinds) != 1:
            errors.append(f"case {cid}: give exactly one of tool, not_tool or reply")
        for key in ("tool", "not_tool"):
            name = case.get(key)
            if name is None:
                continue
            tool = names.get(name)
            if tool is None:
                errors.append(f"case {cid}: {key} {name!r} is not in tools.json")
            elif "actions" in tool["x_doddy"]:
                errors.append(f"case {cid}: name the tool a group stands for, not the group {name!r}")
    for cid, ids in cases.get("elevenlabs_tests", {}).items():
        if cid not in seen:
            errors.append(f"elevenlabs_tests: {cid!r} is not a case")
        if set(ids) - set(VARIANTS):
            errors.append(f"elevenlabs_tests: {cid!r} has a variant other than {VARIANTS}")
    return errors


def target(name, tools, variant):
    """The tool a variant's agent calls for `name`, and the action it must pass (None when not grouped)."""
    by = {t["name"]: t for t in tools["tools"]}
    group = by[name]["x_doddy"].get("grouped_into")
    if variant == "groups" and group:
        action = next(a for a, t in by[group]["x_doddy"]["actions"].items() if t == name)
        return group, action
    return name, None


def render(cases, tools, variant, extra_ids):
    by = {t["name"]: t for t in tools["tools"]}

    def tool_id(name):
        tid = extra_ids.get(name) or by[name]["x_doddy"].get("elevenlabs_tool_id")
        if not tid or tid == "not_synced":
            raise SystemExit(f"no ElevenLabs id for {name}: pass it in the ids file")
        return tid

    bodies = []
    for case in cases["cases"]:
        history = [{"role": "agent", "message": cases["opening"], "time_in_call_secs": 0},
                   {"role": "user", "message": case["say"], "time_in_call_secs": 3}]
        body = {"name": f"Doddy main [{variant}] · {case['id']}: {case['say']}", "chat_history": history}
        if case.get("variables"):
            body["dynamic_variables"] = case["variables"]
        if "reply" in case:
            body.update({"type": "llm", "success_condition": case["reply"],
                         "success_examples": [{"type": "success", "response": "Lizbona."}],
                         "failure_examples": [{"type": "failure", "response": "Sprawdzę to dla ciebie. Chcesz, żebym poszukał?"}]})
        else:
            name, action = target(case.get("tool") or case["not_tool"], tools, variant)
            kind = "client" if by[name]["x_doddy"]["runs_on"] == "phone" else "webhook"
            params = [{"path": "action", "eval": {"type": "exact", "expected_value": action}}] if action else []
            body.update({"type": "tool", "check_any_tool_matches": True, "tool_call_parameters": {
                "referenced_tool": {"id": tool_id(name), "type": kind},
                "parameters": params,
                "verify_absence": "not_tool" in case,
            }})
        bodies.append({"case": case["id"], "body": body})
    return bodies


def main(argv):
    cases, tools = load()
    if len(argv) >= 2 and argv[1] == "check":
        errors = check(cases, tools)
        if errors:
            print("FAIL voice agent tests (voice-agent/tests/main-agent.json)")
            for e in errors:
                print(f"  - {e}")
            return 1
        print(f"PASS voice agent tests: {len(cases['cases'])} cases, {len(cases.get('elevenlabs_tests', {}))} with ElevenLabs ids")
        return 0
    if len(argv) >= 3 and argv[1] == "render" and argv[2] in VARIANTS:
        extra = json.loads(Path(argv[3]).read_text(encoding="utf-8")) if len(argv) > 3 else {}
        print(json.dumps(render(cases, tools, argv[2], extra), ensure_ascii=False, indent=1))
        return 0
    print("usage: voice_agent_tests.py check | render live|groups [IDS.json]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
