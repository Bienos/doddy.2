#!/usr/bin/env bash
# Tests for scripts/ci_needs_mac.sh (ADR-497): which pull requests need the hosted macOS build.
# The costly mistake is skipping the Mac for a change that reaches the app, so most cases are those.
set -uo pipefail
cd "$(dirname "$0")/.."

failures=0
expect() {  # expected (true|false), description, changed paths...
  local want=$1 what=$2; shift 2
  local got
  got=$(printf '%s\n' "$@" | scripts/ci_needs_mac.sh 2>/dev/null)
  if [ "$got" = "mac=$want" ]; then
    echo "ok    mac=$want  $what"
  else
    echo "FAIL  wanted mac=$want, got '${got}': $what"
    failures=$((failures + 1))
  fi
}

# Changes that reach the app build or its tests: the Mac runs.
expect true "app source" DoddyApp/Features/Voice/VoiceView.swift
expect true "shared source" Shared/IslandArt/IslandPose.swift
expect true "shared package" Packages/DoddyCore/Sources/DoddyCore/VoiceConversationGate.swift
expect true "widget and share targets" DoddyWidgets/A.swift DoddyShare/B.swift
expect true "unit and UI tests" DoddyTests/X.swift DoddyUITests/Y.swift
expect true "Info.plist and entitlements" Config/Doddy-Info.plist
expect true "an Xcode spec" project-iphone.yml
expect true "the Makefile" Makefile
expect true "voice prompt bundled in the app" voice-agent/instructions.md
expect true "voice tools bundled in the app" voice-agent/tools.json
expect true "voice session bundled in the app" voice-agent/session.json
expect true "the workflow itself" .github/workflows/ios.yml
expect true "the check script the Mac runs" scripts/ci.sh
expect true "the Mac selector itself" scripts/ci_needs_mac.sh
expect true "a generator the Mac runs" tools/build_strings_catalog.py
expect true "a Markdown file inside the app folder" DoddyApp/README.md
expect true "a folder nobody listed yet" newthing/file.txt
expect true "a top-level file nobody listed yet" Brewfile
expect true "one app file among many docs" docs/a.md STATUS.md Shared/x.swift DECISIONS.md
expect true "a deleted app file (listed under its old path)" DoddyApp/Old.swift docs/new-home.md
expect true "no files listed at all"

# Changes that can't reach the app: the Mac is skipped.
expect false "docs only" docs/implementation/VOICE_SESSION_STARTS.md
expect false "Ubuntu-only CI helpers" scripts/ci_groups.sh scripts/test_ci_groups.sh scripts/test_screen_models.sh scripts/ci_install_ubuntu_packages.sh scripts/test_ci_install_ubuntu_packages.sh scripts/ci_content_mtimes.sh scripts/test_ci_content_mtimes.sh scripts/ci-python-requirements.txt scripts/ci_nightly_alert.sh scripts/test_ci_nightly_alert.sh
expect false "Ubuntu-only workflows" .github/workflows/pr-guard.yml .github/workflows/vercel-blocked-status.yml
expect true "an app change alongside Ubuntu CI helpers" scripts/test_screen_models.sh DoddyApp/A.swift
expect false "a change note and a decision file" changes/ui-smoke.md docs/decisions/2026-11-07-x.md
expect false "top-level notes" STATUS.md DECISIONS.md README.md BUILD_AND_TEST.md
expect false "agent notes in app folders" DoddyApp/CLAUDE.md Packages/DoddyCore/CLAUDE.md
expect false "servers and site" server/messaging/src/index.ts backend/src/a.ts gateway/api/b.js site/index.html
expect false "the web app (ADR-600)" web/src/App.tsx web/package.json web/e2e/workspace.spec.ts contracts/web/link-code.json
expect true "the web app's asset generator, which the Mac's ci.sh runs" tools/gen_web_assets.py
expect false "secrets manifest and env templates" secrets/manifest.json backend/.env.op
expect false "voice agent notes that aren't bundled" voice-agent/README.md voice-agent/phone/instructions.md
expect false "paused Watch and Mac apps (ADR-572)" DoddyWatch/A.swift DoddyWatchWidgets/B.swift DoddyMac/C.swift DoddyMacWidgets/D.swift Config/DoddyWatch.entitlements Config/DoddyMac-Info.plist project-watch.yml project-mac.yml
expect true "the Watch app's neighbours still run it" DoddyWatch/A.swift DoddyApp/Features/Watch/PhoneWatchLink.swift
expect true "the shared widget file the Watch also reads" Shared/Widgets/WidgetSnapshotFile.swift
expect false "design sources and archives" design/dynamic-island-v4/a.svg assets/brand_candidate/x.png reference/old.md
expect false "translations sources and blog" l10n/pl.json blog/post.md
expect false "deploy and pack files" render.yaml MANIFEST.json PACKAGE_MANIFEST.json skills-lock.json .gitignore
expect false "agent tooling" .claude/settings.json .agents/skills/x.md
expect false "blank lines are ignored" "" docs/a.md ""
expect false "Studio skills (Anthropic's container, not the app)" studio-skills/doddy-docs/render_brief.py studio-skills/doddy-brand/SKILL.md

# The required `ios-build` check must report on every pull request (30 Nov 2026): the real job when a file reaches
# the app, and a job named exactly `ios-build` that only passes when `changes` said none does. Without it a docs-only
# pull request waits forever, because the skipped matrix job reports under its unexpanded name.
if python3 -I - .github/workflows/ios.yml <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
jobs = dict(re.findall(r"(?ms)^  ([a-z][a-z0-9-]*):\n(.*?)(?=^  [a-z][a-z0-9-]*:\n|\Z)", text))
real = jobs.get("ios-build", "")
stub = jobs.get("ios-build-not-needed", "")
ok = ("needs.changes.outputs.mac == 'true'" in real
      and re.search(r"(?m)^    name: ios-build$", stub)
      and "needs.changes.outputs.mac != 'true'" in stub
      and "github.event_name == 'pull_request'" in stub
      and "always()" not in stub)
sys.exit(0 if ok else 1)
PY
then
  echo "ok    ios-build reports on a pull request that can't reach the app (job ios-build-not-needed)"
else
  echo "FAIL  .github/workflows/ios.yml: a pull request with mac=false needs a job named exactly 'ios-build' (ios-build-not-needed), run only when changes.outputs.mac != 'true' and never with always()"
  failures=$((failures + 1))
fi

if [ "$failures" -ne 0 ]; then echo "$failures case(s) failed"; exit 1; fi
echo "all cases pass"
