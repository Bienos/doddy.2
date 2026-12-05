#!/usr/bin/env python3
"""Tests for scripts/voice_agent_candidates.py, with fixtures only: no network, no model, no ElevenLabs.

  python3 -I scripts/test_voice_agent_candidates.py
"""
import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import voice_agent_candidates as vac  # noqa: E402

FIX = HERE / "fixtures" / "voice_agent_candidates"
PROMPT = vac.INSTRUCTIONS.read_text(encoding="utf-8")
TOOLS, SESSION, EVALUATION, TESTS = vac._spec_files()


def line_starting(prefix):
    hits = [line for line in PROMPT.split("\n") if line.startswith(prefix)]
    assert len(hits) == 1, f"fixture anchor {prefix!r} found {len(hits)} times in instructions.md"
    return hits[0]


CORRECTION = line_starting("- A correction replaces only the detail it corrects")
DECLINED = line_starting('- "declined" means nothing was done')


def candidate(*edits, base=None):
    return {"candidate_id": "fixture", "base_sha256": base or vac.sha256(PROMPT), "edits": list(edits)}


GOOD_EDIT = {"section": "Conversation rules", "op": "insert_after", "anchor": CORRECTION,
             "text": "- After a correction, say back only the corrected detail once (\"Na piątek, siedemnastą.\") and run one tool.",
             "targets": ["doddy_correction_applied"], "why": "Corrections were applied twice in three failed conversations."}


def validate(cand, prompt=PROMPT):
    return vac.validate(cand, prompt, EVALUATION, TOOLS, SESSION)


def run_cli(*args):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
        code = vac.main(["voice_agent_candidates.py", *args])
    return code, out.getvalue()


class RequestBuilding(unittest.TestCase):
    def test_digest_markdown_gives_failing_criteria_and_only_finished_cases(self):
        failures = vac.parse_failures((FIX / "digest.md").read_text(encoding="utf-8"))
        self.assertEqual([c["id"] for c in failures["criteria"]],
                         ["doddy_correction_applied", "doddy_did_the_task", "doddy_memory_honest", "not_a_known_criterion"])
        req = vac.build_request(failures, PROMPT, EVALUATION, TESTS, "voice-agent/instructions.md")
        self.assertEqual([c["id"] for c in req["failing_criteria"]], ["doddy_correction_applied", "doddy_memory_honest"])
        self.assertEqual(req["unknown_criteria_left_out"], ["not_a_known_criterion"])
        self.assertEqual(req["failing_criteria"][0]["failure_rate"], 0.3)
        self.assertIn("Unknown", req["failing_criteria"][0]["goal_prompt"])  # the criterion's own text from evaluation.json
        self.assertEqual([c["id"] for c in req["finished_cases"]], ["verdict-doddy-correction-applied-2026-12-05"])
        self.assertEqual(req["draft_cases_left_out"], 1)
        self.assertEqual(req["base"]["sha256"], vac.sha256(PROMPT))
        self.assertIn("Conversation rules", [s["heading"] for s in req["sections"]])
        self.assertIn("calendar-read", req["existing_tests"])
        md = vac.request_markdown(req, PROMPT)
        self.assertIn("Never remove or reword a line about approval", md)
        self.assertIn(PROMPT, md)
        self.assertNotIn("<OWNER", md)

    def test_hand_written_json(self):
        failures = vac.parse_failures((FIX / "hand_written.json").read_text(encoding="utf-8"))
        req = vac.build_request(failures, PROMPT, EVALUATION, TESTS, "x")
        self.assertEqual([c["id"] for c in req["failing_criteria"]], ["doddy_true_to_results"])
        self.assertEqual(len(req["finished_cases"]), 1)

    def test_request_without_propose_writes_files_and_calls_nothing(self):
        called = []
        original = vac.propose_with_anthropic
        vac.propose_with_anthropic = lambda *a, **k: called.append(a)
        try:
            with tempfile.TemporaryDirectory() as d:
                code, out = run_cli("request", str(FIX / "digest.md"), "--out", d)
                self.assertEqual(code, 0)
                self.assertTrue((Path(d) / "request.json").exists() and (Path(d) / "request.md").exists())
                self.assertFalse((Path(d) / "candidate.json").exists())
        finally:
            vac.propose_with_anthropic = original
        self.assertEqual(called, [])
        self.assertIn("dry run: no model was called", out)

    def test_propose_needs_a_key_from_the_environment_and_never_shows_it(self):
        opened = []
        with self.assertRaises(SystemExit) as no_key:
            vac.propose_with_anthropic("text", "some-model", env={}, opener=lambda *a, **k: opened.append(a))
        self.assertEqual(opened, [])
        self.assertIn("nothing was sent", str(no_key.exception))

        secret = "sk-test-not-a-real-key"

        def failing(req, timeout):
            self.assertEqual(req.get_header("X-api-key"), secret)
            raise vac.urllib.error.HTTPError(req.full_url, 401, "unauthorized " + secret, {}, None)
        with self.assertRaises(SystemExit) as err:
            vac.propose_with_anthropic("text", "some-model", env={"ANTHROPIC_API_KEY": secret}, opener=failing)
        self.assertIn("HTTP 401", str(err.exception))
        self.assertNotIn(secret, str(err.exception))

    def test_reply_parsing(self):
        cand = vac.candidate_from_reply("Here:\n```json\n" + json.dumps(candidate(GOOD_EDIT)) + "\n```\n")
        self.assertEqual(cand["edits"][0]["section"], "Conversation rules")
        with self.assertRaises(SystemExit):
            vac.candidate_from_reply("no json here")


class Validation(unittest.TestCase):
    def test_small_targeted_edit_is_valid(self):
        r = validate(candidate(GOOD_EDIT))
        self.assertTrue(r["ok"], r["errors"])
        self.assertIn(GOOD_EDIT["text"], r["prompt"])
        self.assertEqual(r["summary"]["removed_lines"], 0)
        self.assertEqual(r["summary"]["targets"], ["doddy_correction_applied"])
        self.assertEqual(vac.INSTRUCTIONS.read_text(encoding="utf-8"), PROMPT)  # never written

    def test_diff_guard_blocks_a_deleted_approval_line(self):
        r = validate(candidate({"section": "Do it first; a card only before a change, and a yes is enough (ASK-01)", "op": "delete",
                                "anchor": DECLINED, "targets": ["doddy_did_the_task"], "why": "shorter"}))
        self.assertFalse(r["ok"])
        self.assertTrue(any(e.startswith("diff guard:") for e in r["errors"]), r["errors"])

    def test_diff_guard_blocks_rewording_a_protected_line(self):
        r = validate(candidate({"section": "Do it first; a card only before a change, and a yes is enough (ASK-01)", "op": "replace",
                                "anchor": DECLINED, "text": '- "declined" means nothing was done.',
                                "targets": ["doddy_did_the_task"], "why": "shorter"}))
        self.assertTrue(any(e.startswith("diff guard:") for e in r["errors"]), r["errors"])

    def test_spec_check_runs_on_the_candidate(self):
        edit = dict(GOOD_EDIT, text="- Use {{undeclared_thing}} when it helps.")
        r = validate(candidate(edit))
        self.assertFalse(r["ok"])
        self.assertTrue(any(e.startswith("spec check:") and "undeclared_thing" in e for e in r["errors"]), r["errors"])

    def test_a_rule_the_base_already_breaks_is_shown_not_blamed(self):
        live = PROMPT.replace(CORRECTION, CORRECTION + "\n- Live-only line with {{live_only_variable}}.")
        r = validate(candidate(GOOD_EDIT, base=vac.sha256(live)), prompt=live)
        self.assertTrue(r["ok"], r["errors"])
        self.assertTrue(any("live_only_variable" in w for w in r["warnings"]), r["warnings"])

    def test_spec_check_keeps_the_dod03_line(self):
        ai_line = next(line for line in PROMPT.split("\n") if "AI, not a person" in line)
        r = validate(candidate({"section": "Identity", "op": "delete", "anchor": ai_line,
                                "targets": ["doddy_language_and_brevity"], "why": "shorter"}))
        self.assertTrue(any("DOD-03" in e for e in r["errors"]), r["errors"])
        self.assertTrue(any(e.startswith("diff guard:") for e in r["errors"]), r["errors"])

    def test_budget_and_shape(self):
        self.assertTrue(any(e.startswith("budget:") for e in validate(candidate(dict(GOOD_EDIT, text="- " + "x" * 700)))["errors"]))
        self.assertTrue(any(e.startswith("stale:") for e in validate(candidate(GOOD_EDIT, base="0" * 64))["errors"]))
        self.assertTrue(any("headings" in e for e in validate(candidate(dict(GOOD_EDIT, text="# New section")))["errors"]))
        self.assertTrue(any("target" in e for e in validate(candidate(dict(GOOD_EDIT, targets=["made_up"])))["errors"]))
        self.assertTrue(any("anchor" in e for e in validate(candidate(dict(GOOD_EDIT, anchor="not a line")))["errors"]))
        self.assertTrue(any("budget:" in e for e in validate(candidate(*[GOOD_EDIT] * 9))["errors"]))
        self.assertFalse(validate({"edits": []})["ok"])

    def test_loosening_words_are_flagged_for_the_owner(self):
        r = validate(candidate(dict(GOOD_EDIT, text="- Book the table without asking when the user sounds sure.")))
        self.assertTrue(r["warnings"])

    def test_cli_refuses_to_write_instructions_md(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "c.json"
            path.write_text(json.dumps(candidate(GOOD_EDIT)), encoding="utf-8")
            code, _ = run_cli("validate", str(path), "--write-prompt", str(vac.INSTRUCTIONS))
            self.assertEqual(code, 2)
            self.assertEqual(vac.INSTRUCTIONS.read_text(encoding="utf-8"), PROMPT)
            code, out = run_cli("validate", str(path), "--write-prompt", str(Path(d) / "p.md"))
            self.assertEqual(code, 0, out)
            self.assertIn(GOOD_EDIT["text"], (Path(d) / "p.md").read_text(encoding="utf-8"))


class Plan(unittest.TestCase):
    def test_plan_is_a_dry_run_with_rollback(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "c.json"
            path.write_text(json.dumps(candidate(GOOD_EDIT)), encoding="utf-8")
            code, out = run_cli("plan", str(path))
            self.assertEqual(code, 0)
            p = json.loads(out)
            self.assertTrue(p["dry_run"])
            self.assertFalse(p["executed"])
            self.assertTrue(p["rollback"])
            self.assertIn("agents_create_branch", [s["elevenlabs_tool"] for s in p["steps"]])
            self.assertIn("test_4401m8qbz614ea4vzpy7x3r0zkzp", next(s for s in p["steps"] if s["elevenlabs_tool"] == "agents_run_tests")["payload"]["test_ids"])
            bad = Path(d) / "bad.json"
            bad.write_text(json.dumps(candidate(dict(GOOD_EDIT, op="delete", anchor=DECLINED, section="Do it first; a card only before a change, and a yes is enough (ASK-01)"))), encoding="utf-8")
            code, out = run_cli("plan", str(bad))
            self.assertEqual(code, 1)
            self.assertIn("no plan for a blocked candidate", out)


class Comparer(unittest.TestCase):
    def load(self, name):
        return json.loads((FIX / name).read_text(encoding="utf-8"))

    def test_improvement_without_regression_is_adopt_eligible(self):
        r = vac.compare_runs(self.load("results_main.json"), self.load("results_candidate.json"), TESTS, ["doddy_correction_applied"])
        self.assertEqual(r["recommendation"], "adopt-eligible", r["reasons"])
        rows = {t["test"]: t for t in r["tests"]}
        self.assertEqual(rows["reminder-add"]["delta"], 0.5)  # test id mapped back to the case id
        self.assertEqual(rows["fixture-new-case"]["candidate"], 0.5)  # a test known only by its rendered name
        crit = {c["criterion"]: c for c in r["criteria"]}
        self.assertEqual(crit["doddy_correction_applied"]["main"], 0.25)
        self.assertIn("owner decides", r["note"])

    def test_regression_or_unknown_blocks_adoption(self):
        r = vac.compare_runs(self.load("results_main.json"), self.load("results_regressed.json"), TESTS, ["doddy_correction_applied"])
        self.assertEqual(r["recommendation"], "do-not-adopt")
        self.assertTrue(any("calendar-read" in x for x in r["reasons"]))
        self.assertTrue(any("unknown" in x for x in r["reasons"]))

    def test_no_improvement_on_the_target_blocks_adoption(self):
        same = self.load("results_main.json")
        r = vac.compare_runs(same, same, TESTS, ["doddy_correction_applied", "doddy_memory_honest"])
        self.assertEqual(r["recommendation"], "do-not-adopt")
        self.assertTrue(any("doddy_memory_honest" in x for x in r["reasons"]))

    def test_cli_prints_tables(self):
        code, out = run_cli("compare", str(FIX / "results_main.json"), str(FIX / "results_candidate.json"),
                            "--targets", "doddy_correction_applied")
        self.assertEqual(code, 0)
        self.assertIn("Recommendation: adopt-eligible", out)
        self.assertIn("| reminder-add | 50% | 100% | +50 pt | 2/2 |", out)


if __name__ == "__main__":
    unittest.main(verbosity=1)
