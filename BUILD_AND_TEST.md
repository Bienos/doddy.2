# Build and test

Agent execution audit (18 Nov 2026): [actual results and scenario coverage](DODDY_AGENT_TEST_RESULTS.md) and [implementation/rollout](DODDY_IMPLEMENTATION_SUMMARY.md). New tests cover exact-user-request authorization, call report evidence, structured call destinations and durable errand progress. Messaging database tests require a **disposable** `TEST_DATABASE_URL` and run serially; they drop its schema. Linux Core/state tests do not compile `VoiceSessionController`, SwiftUI report/progress views or ActivityKit. Those need the normal Mac `ios-build` and device checks before release.

For local iteration, run the smallest check that exercises the change. Documentation-only edits do not need an iOS build; use the relevant Swift test filter or server test for code changes. PR CI already selects affected groups and cancels older PR runs. The Node job installs backend dependencies for browser tests only when Playwright Chromium is available.

On pull requests, `docs/decisions/*.md` alone no longer starts a heavy Linux test group. The always-on checks still run; other documentation remains conservatively classified because some files are test inputs. A main push still runs all Linux groups.

The Linux Swift group runs the call, messages, price-watch, open-loops and training-log model suites together with `scripts/test_screen_models.sh`. The individual model test scripts remain available for a focused local run.

Recall benchmark (6 Dec 2026): `scripts/recall_benchmark.sh` runs test sets v1 and v2 on any OS (word search, and hybrid recall with the Linux test embedder) against their baselines and writes `docs/quality/RECALL_BENCHMARK.md` and `RECALL_BENCHMARK_V2.md`. On a Mac only, `scripts/recall_benchmark_on_device.sh` (or `make recall-on-device`) runs both sets through hybrid recall with Apple's on-device model, downloading it once if needed, and writes `docs/quality/RECALL_BENCHMARK_ON_DEVICE.md` with a sweep over the similarity floor and margin; it fails if no report was written. CI doesn't run it (on Linux the test compiles to nothing; elsewhere it skips unless the script asks). What it decides: [MEANING_SEARCH_STATUS.md](docs/implementation/MEANING_SEARCH_STATUS.md).

Memory retrieval diagnostics (10 Nov 2026): see [memory/RAG implementation evidence](docs/architecture/memory-rag/DODDY-MEMORY-RAG-IMPLEMENTATION.md). The opt-in `DODDY_MEMORY_BENCHMARK=1 swift test --package-path Packages/DoddyCore --filter MemoryRetrievalBenchmarkTests` runs synthetic quality and timing fixtures without keys, user data or model calls. Routine tests skip these observational benchmarks. Run on a quiet machine in the same configuration before/after; Mac results do not establish iPhone voice latency. Static checks require a current Python (the existing generator uses Python 3.12+ syntax), PyYAML, ReportLab and Matplotlib.

How to build Doddy, run its tests and checks, and what CI runs. What is live is in [STATUS.md](STATUS.md); each
platform's page is in [docs/platforms/](docs/platforms/README.md).

**What runs where (7 Nov 2026).** Everything on this page runs in CI. The Linux jobs run the checks, the Swift
package tests and the servers' tests. The hosted Mac job (`ios-build`: macOS 26, Xcode 26.6) builds the app and runs
its unit and UI tests in the iPhone simulator. Nothing in CI runs on a real iPhone: device checks are recorded by hand
(`STATUS.md`, "On a phone").

## Prerequisites

| Need | For | Notes |
|---|---|---|
| Swift 6 toolchain | `Packages/DoddyCore` tests (any OS) | CI's Linux job uses the `swift:6.1-noble` image; macOS uses Xcode's Swift |
| Python 3, with PyYAML | the checks and generators (`scripts/ci.sh --only checks`) | without PyYAML, the platform-spec check is NOT RUN |
| Node.js 22 | `backend/`, `server/`, `gateway/`, `web/`, `site/`, `tools/secrets/` | `backend/` asks for ≥ 22.22.3 (`@composio/core`); `server/messaging/` for ≥ 22.12 |
| A disposable Postgres database | `server/messaging/` database tests | `TEST_DATABASE_URL`; CI uses Postgres 16. The tests drop its schema |
| macOS with Xcode 26.6 | building the app, unit and UI tests | the version CI pins (`.github/workflows/ios.yml`, `xcodeVersion` in `project.yml`) |
| [XcodeGen](https://github.com/yonaskolb/XcodeGen) | generating `Doddy.xcodeproj` | `brew install xcodegen` on your own Mac; a development tool, not shipped. GitHub's Mac jobs use a pinned version instead (below) |

Deployment target: **iOS 17.0**, iPhone and iPad (`TARGETED_DEVICE_FAMILY 1,2` in `project.yml`). Swift language
mode 6.

## On any computer (no Xcode needed)

```sh
make test-core                 # the Swift package's tests; on Linux the Makefile adds the SQLite flags
scripts/ci.sh --only checks    # pack integrity, guards, voice agent specs, generated files up to date, CI scripts' own tests
scripts/ci.sh --core-only      # every Linux group: checks, swift, backend, node, messaging
# or a Swift package test by hand (both flags on Linux only):
swift test --package-path Packages/DoddyCore -Xswiftc -DSQLITE_DISABLE_SNAPSHOT -Xlinker --allow-shlib-undefined
```

`scripts/ci.sh` takes `--only` with any of `checks`, `swift`, `backend`, `node`, `messaging` and `ios`, comma
separated. Each hosted Linux job runs one group. `scripts/ci.sh` **without** flags needs Xcode too; if it cannot run a
step it prints `NOT RUN` and exits non-zero (exit 2 = blocked, 1 = failure, 0 = everything passed). `--core-only` exits
0 only for its own narrower scope and still prints the iOS step as `NOT RUN`.

The voice agents' specs are checked in the `checks` group, or by hand:
```sh
python3 -I scripts/voice_agent_spec.py check                     # the main agent (voice-agent/)
python3 -I scripts/voice_agent_spec.py check --agent phone       # voice-agent/phone/
python3 -I scripts/voice_agent_spec.py check --agent task-call   # voice-agent/task-call/
python3 -I scripts/test_voice_agent_candidates.py                # the offline prompt-candidate tool, fixtures only
```

Generated files (string catalogs, site pages, blog, web assets, tokens) are never edited or merged by hand: run
`scripts/regen.sh`, then `scripts/ci.sh --only checks`. One `regen.sh` run is enough: `tools/build_site_i18n.py` runs
last, because it translates the English pages that `build_blog.py` and `build_day.py` write; `scripts/test_regen.sh`
(in the `checks` group) checks that.

Privacy manifests: `scripts/check_privacy_manifest.sh` (in the `checks` group, through
`scripts/test_check_privacy_manifest.sh`) checks each bundle's `PrivacyInfo.xcprivacy` against the Swift built into
it: the app, and the widgets, Share and screen extensions, which link DoddyCore and so have manifests of their own.
The app manifest's collected data types must equal DoddyCore's `DataFlow.collectedData`, which names the rows of
"What leaves this iPhone" behind each type: `swift test --package-path Packages/DoddyCore --filter PrivacyManifestTests`
(on Linux add the flags above). Change the list and the manifest together.

Voice startup regression tests (no provider calls or microphone):
`swift test --package-path Packages/DoddyCore --filter 'VoiceTokenSupplyTests|VoiceTokenShelfTests|VoiceStartTimelineTests|VoiceNetworkPreparationTests'`
(on Linux add the same flags as `make test-core`). These cover an unfinished warm-up joined by a press,
single use under concurrent presses, late answers after clear/sign-out, different servers, refusal without
duplicate retries, and the existing expiry/cool-down rules. On an iPhone, test a tap just after opening,
after sign-in/consent and after ending a conversation; end while connecting and sign out while a token is
pending. Check `voice-audio`: one request when the tap joins a warm-up (`token warming`), then
`voice first speaking event after start`. Measure audible playback separately; an SDK speaking event can
arrive before audio. No device latency has been measured for this fix.

Action Button readiness: `TalkStartRulesTests` covers the pre-deadline wait, successful handoff,
actual failure and four-second timeout, including readiness/failure arriving at the deadline.
On an unlocked iPhone with voice already configured, press the **Talk to Doddy control** from
another app: check for a connecting popup before the greeting, then ask a question, request an
action and check that its approval card still requires approval. Test cold/warm starts, denied
microphone/Live Activities, an interrupted start and a second press to end. An unready timeout
must offer to open Doddy and must never start a delayed microphone afterward. Expansion and
background microphone behaviour require a device; simulator compilation alone cannot verify them.

Action Button audio session (decision `2026-11-12-action-button-audio-and-island`):
`swift test --package-path Packages/DoddyCore --filter ConversationAudioHoldsTests` covers who sets the session
up (LiveKit for every start but one without opening Doddy), a stale hold dropped by a newer start, and a late
release that must not switch off a newer conversation's session. On an iPhone, press the Action Button with
music playing in another app: the `voice-audio` connect line says `audio session held by Doddy … mixing with
other apps ON`, Doddy is heard and hears you, the music keeps playing, and after Stop the log says `audio session
given back to LiveKit`. The island faces come from `python3 -I tools/whole_doddy/cut_faces.py .`; a second run
must change nothing.

Provider network preparation: `VoiceNetworkPreparationTests` covers every permission/readiness gate,
the two-minute request budget and its independence from token use, plus content-free SDK timing formatting.
The native `DoddyTests/VoiceNetworkHostTests` checks our prewarm host against the pinned ElevenLabs
SDK using its offline provided-token path. On a device, compare cold/warm room and agent-ready timings
(`voice transport timing`) and separately measure audible speech; no room or microphone should start
before a tap. The prewarm log says requested, because LiveKit's internal HEAD runs asynchronously and
swallows network failures; it cannot establish that a connection was prepared or the HEAD succeeded.

Merged database migrations are frozen by tests: `DoddyDatabaseFrozenMigrationsTests` (the phone's 26 in
`DoddyDatabase.swift`, in the `swift` group) and `server/messaging/test/migrationsFrozen.test.ts` (the server's
SQL files, 001 to 040 on 15 Nov 2026, 38 of them, with no 011, 031 or 035 on `main`, in the `messaging` group). Renaming, reordering or removing a merged migration,
or adding a server file that sorts before an applied one, fails CI; a new migration appends its name to the list in
the same commit. The main server's (`backend/migrations/`, since 5 Dec 2026) are frozen the same way by
`backend/test/migrationsFrozen.test.ts`, which also pins each file's SHA-256, so editing a merged one fails too (in the
`backend` group).

Doddy Web's browser tests (`npm run e2e --prefix web`: the real backend in mock mode and Chromium) run in
`scripts/ci.sh --only node` only where a Playwright Chromium is installed (`PLAYWRIGHT_BROWSERS_PATH`). The hosted
`node` job has none, so CI lists them SKIPPED, never passed; run them by hand (`docs/platforms/web.md`, "Test").
With a Chromium of another build than the pinned Playwright, point `PLAYWRIGHT_CHROMIUM` at its `chrome` binary.

### Gateway (Node, no network, no keys)

```sh
cd gateway && npm install && npm test && npm run typecheck   # see gateway/README.md
```
The app hasn't used the gateway since 22 Oct (ADR-586, ADR-587); it stays until the owner decides to delete it. It has
never been called against the real OpenAI API.

### Messaging server (Node 22 + Postgres)
The `messaging` group installs and tests `server/messaging/` (Messages, errands, leaflets, texts and calls, Studio, push).
Set `TEST_DATABASE_URL` to a **disposable** Postgres database (the tests drop its schema); without it the database
tests are listed as SKIPPED. The hosted Linux job provides one. See `server/messaging/README.md`. The app has the
live server's address built in (`DoddyApp/Infrastructure/Server/ServerConfig.swift`); a Debug build can point at
another one in Settings.

## On a Mac

```sh
brew install xcodegen
make project                   # xcodegen generate --spec project.yml  -> Doddy.xcodeproj (iPhone/iPad; Watch and Mac are paused, ADR-572)
make project-iphone            # or: the same app with no entitlements, for a free Apple team -> DoddyiPhone.xcodeproj
xcodebuild -list -project Doddy.xcodeproj
xcodebuild test -project Doddy.xcodeproj -scheme Doddy \
  -destination 'platform=iOS Simulator,name=iPhone 17'   # pick any installed iPhone simulator
# or all of the above plus the Linux-safe steps:
scripts/ci.sh                  # set DODDY_DESTINATION to override the simulator
```

`Doddy.xcodeproj` is generated from `project.yml` and never committed (`.gitignore`); `make project`, `scripts/ci.sh`
and Xcode Cloud's `ci_scripts/ci_post_clone.sh` generate it. TestFlight builds come from Xcode Cloud only (ADR-697,
`docs/implementation/XCODE_CLOUD.md`).

**Pinned tool versions in CI.** The Mac jobs install XcodeGen with `scripts/install_xcodegen.sh`: the
exact release in the script (2.46.0), downloaded from its GitHub release and unpacked only when its SHA-256 equals the
checksum in the script. To move it, change `version` and `sha256` together in a pull request of their own; the checks
group tests the installer with a stand-in download (`scripts/test_install_xcodegen.sh`). Render's builds of `backend/`
and `server/messaging/` run `npm ci --ignore-scripts` (none of their locked packages has an install script; if one
gains one, remove the flag for that service; `scripts/check_render_install_scripts.py`, in the checks group, fails
when a folder installed with the flag has a locked package with an install script, or a lifecycle script of its own),
while `web/`, whose build tool esbuild has an install script, installs as before. The same group fails when a tracked
file downloads something and hands it straight to a shell (`scripts/check_no_pipe_to_shell.py`): download to a file,
check its SHA-256, then run it, as `scripts/install_xcodegen.sh` does. `web/` tests run on Vitest 4.1.12.

The `checks` and `messaging` jobs install PyYAML, reportlab and matplotlib with pip from
`scripts/ci-python-requirements.txt` (exact versions; Python 3.13 from `actions/setup-python`, pip cache on),
not from apt (25 Nov 2026: the apt packages took 94-97 s a job). The Ubuntu 24.04 Swift and Node jobs
install their few system packages through `scripts/ci_install_ubuntu_packages.sh`. It tries the HTTPS kernel.org Ubuntu mirror first, with
isolated package lists and authenticated by the runner's existing Ubuntu archive keyring; if that
fails, it falls back to the image's own apt sources (the order was the other way round until
25 Nov 2026, when the plain-http sources had stalled for 60 to 121 s in three jobs of one run
before the mirror worked). Release, updates, security and backports stay on Noble; signature/TLS
checks and all test commands stay enabled. Both attempts are bounded and a failed fallback fails
the job. The checks group tests mirror success, mirror update/install failures, fallback failure
and cleanup.
When the runner image already has every requested package installed, setup skips the mirror entirely.

**Hosted CI (`.github/workflows/ios.yml`, ADR-123, ADR-137, ADR-497, ADR-684)** runs these jobs side by side:

- `changes` (Ubuntu, seconds): `scripts/ci_needs_mac.sh` decides whether the pull request needs the macOS build
  (any changed file that can reach an Xcode target or its tests), and `scripts/ci_groups.sh` decides which Linux
  groups it needs. Known Ubuntu-only CI helpers and workflows skip the Mac jobs. Shared entry points such as
  `ios.yml` and `ci.sh` still run them. An unlisted path, or no list, runs everything.
- Linux groups, each `scripts/ci.sh --only <group>`: `checks` (Python generators, guards, specs; always),
  `swift` (package tests, app-logic type-check, model tests; SwiftPM `.build` restored on every run, saved
  by the nightly run and runs by hand, and by a pull request only when it found none; DoddyCore's files get
  times from their content first, `scripts/ci_content_mtimes.sh`, so unchanged files don't recompile), `backend` (three jobs, each with the type-check and
  one third of the test files: `DODDY_BACKEND_TEST_SHARD=i/3`, Node's `--test-shard`;
  `scripts/test_ci_backend_shards.sh` in the checks group fails if a share is missing), `node`
  (gateway, web, site, voice token, secrets tool) and `messaging` (with Postgres). npm downloads are cached.
- `core`: one result for all the Linux groups, green when every group that ran passed (a skipped group is fine).
- `ios-build` (macOS; named `ci` until ADR-811; runner image `macos-26` and Xcode 26.6 pinned):
  `scripts/ci.sh --app-only`: the Swift package tests (pushes to `main` and runs by hand only; on pull
  requests `DODDY_SKIP_PACKAGE_TESTS=1` leaves them to the Linux `swift` job), then the Xcode part (build
  once with `xcodebuild build-for-testing`, unit tests, restart the simulator, UI tests: ADR-561; booting the
  simulator in the background during the build stalled `xcodebuild` and was taken out, decision
  `2026-11-15-faster-mac-ci`; then the
  simulator restarted again and the native island test alone, under an 8-minute watchdog, because the hosted
  simulator sometimes freezes during it: ADR-764). A UI test that failed only because the app would not start
  ("Failed to launch", "Failed to get launch progress") is run once more on a restarted simulator; any other
  failure fails the step as before (`scripts/ci_launch_failures.sh`, decision `2026-11-13-ui-launch-retry`).
  On a pull request (decision `2026-11-25-minimum-checks`) the job only builds: `DODDY_MAC_TESTS=none` compiles
  the app, its extensions and both test targets, runs no test and boots no simulator. The nightly run, a run by
  hand and a pull request labelled `full-ui-tests` run every unit and UI test as above. The `.xcresult` is kept
  as an artifact only when the job failed or was cancelled, and on nightly and by-hand runs.
  Simulator builds pass `COMPILER_INDEX_STORE_ENABLE=NO`, and hosted CI turns on Xcode 26's compilation cache
  (`DODDY_COMPILATION_CACHE=1`, `COMPILATION_CACHE_ENABLE_CACHING=YES`), saving and restoring
  `DerivedData/CompilationCache.noindex` (the nightly run saves it for everyone; a pull request saves it only
  when it found none). Release builds and Xcode Cloud don't use either.
  It no longer
  waits for `core`, and no longer repeats the Node suites. Run the workflow by hand (Actions → iOS build and
  tests → Run workflow) and it always runs.
- A push to `main` runs nothing (since 25 Nov 2026, decision `2026-11-25-minimum-checks`): a squash merge is
  the code its pull request just checked, Xcode Cloud builds `main` for TestFlight, and the nightly run (02:17
  UTC) runs every group and every test on `main`. A newer push to a pull request cancels its older run.
- UI tests wait with `appears(timeout:)` and `pollUntil` (`DoddyUITests/UITestLaunch.swift`), never XCTest's
  `waitForExistence(timeout:)`, whose first look comes only after about a second even when the element is there
  (`scripts/check_ui_test_waits.sh`, in `checks`; decision `2026-11-15-faster-mac-ci`).
- UI tests run in the nightly run, in runs by hand and on pull requests labelled `full-ui-tests`: every UI test
  and the native island test (decision `2026-11-18-nightly-full-ui-and-release`). `DODDY_UI_TESTS=smoke`
  (`LaunchSmokeTests`, `WelcomeUITests`, `LegalAcceptanceUITests`, `PolishSmokeTests`) is still there for a run by
  hand or a local one. Locally `scripts/ci.sh` runs them all unless you set a variable.
- A full run (the nightly run, a run by hand, a `full-ui-tests` pull request) splits the Mac's tests over two Macs
  side by side (since 26 Nov 2026, `DODDY_MAC_SHARD` in `scripts/ci.sh`): `ios-build` runs most UI classes and the
  native island test; `ios-build (2 of 2)` runs the DoddyCore package tests, the unit tests and the UI classes
  listed in `ui_shard2_classes`. A new UI class runs in `ios-build` until it is listed. One Mac took 54 minutes
  for all of it (run 45645801212), two take about 32 (run 45769592823). Four were tried on 26 Nov and took 29
  (run 45777183653) while filling the free plan's five Macs, so it went back to two on 27 Nov. A pull request still
  uses one Mac, `ios-build`, which only builds.
- When the nightly run is red, the `nightly-alert` job opens a GitHub issue "Nightly run on main failed" (GitHub
  emails the repository's watchers), comments on it on each further red night, and closes it on the next green
  one (`scripts/ci_nightly_alert.sh`, since 26 Nov 2026). An open issue of that name means `main` is red now.
- Package versions: the app's two outside packages are exact in `project.yml` (ElevenLabs 3.3.1, LiveKit
  2.19.0), and `Config/Package.resolved` (committed, #236) locks every package they pull in too. `make project`,
  `scripts/ci.sh` and Xcode Cloud's `ci_post_clone.sh` copy it into the generated project, CI fails when resolution
  changes it, and each Mac run keeps what it resolved as the `app-package-resolved` artifact. Xcode Cloud's resolve
  call also passes `-onlyUsePackageVersionsFromResolvedFile`, so it fetches only the pinned versions and fails when
  the file is out of date (`DODDY_PACKAGES_FREE=1` in the workflow lifts that for one build; not tried on Xcode Cloud
  yet, `docs/implementation/XCODE_CLOUD.md`). `Packages/DoddyCore/Package.resolved` (committed) pins the package's
  own dependencies for its tests; Xcode Cloud's script deletes its copy of it before resolving. To move versions
  later: `make update-packages` on a Mac, then commit `Config/Package.resolved` (decision
  `docs/decisions/2026-11-07-reproducible-app-builds.md`).
- The Mac job resolves the packages first, and tries again (4 attempts, waiting 30 s, 60 s, 90 s) when a
  download fails, such as the `badResponseStatusCode(504)` that github.com release downloads of the LiveKit
  binary frameworks gave on 8 Nov 2026 (`xcodebuild` exit 74). Any other error is not retried, and the step
  still fails after the last attempt and compilation does not start. The build uses the generated scheme
  directly, so CI does not list the project separately. `CI_FETCH_TRIES` and `CI_FETCH_WAIT` change the numbers.
  Search for `Elapsed:` in the CI script output to see the time for resolution, compilation, simulator
  restarts and each test pass.
- GitHub no longer compiles Release (the nightly `ios-release` job was removed on 27 Nov 2026): Xcode Cloud's
  archive compiles Release for every merge to `main`, so a Release-only error shows up there. Locally,
  `DODDY_RELEASE_BUILD=only scripts/ci.sh --app-only` builds only Release for a device, and `DODDY_RELEASE_BUILD=1`
  adds it after the tests.
- `sensitive-paths` (`.github/workflows/pr-guard.yml`, ADR-811): lists the files of a pull request that change how
  Doddy is signed, configured, deployed or governed (`scripts/check_sensitive_paths.sh` has the list). Since
  25 Nov 2026 it never fails and no label is needed (decision `2026-11-25-minimum-checks`); it keeps its name
  because the `main` ruleset requires it. The script runs from the default branch, never from the pull request;
  the job has a read-only token and no secrets. `.github/CODEOWNERS` names the owner for the same paths. To try
  the list locally:
  `git diff --name-only origin/main... | scripts/check_sensitive_paths.sh`.
- `Vercel blocked status` (`.github/workflows/vercel-blocked-status.yml`, decision
  `2026-11-09-vercel-blocked-status`): an old Vercel account still connected to the repository marks every push
  "Account is blocked."; on `claude/…` branches, which the live team doesn't build (ADR-498), this replaces that
  red with "Skipped". It never touches `main` or any other Vercel message (`scripts/vercel_blocked_status.sh`).

Locally: `scripts/ci.sh --only swift,backend` runs just those groups; `--app-only` is what the Mac job runs.

**Timings measured 7 Nov 2026** (49 finished runs, `docs/engineering/AUDIT_2026-11-07.md`): a run takes 50
minutes at the median, 59 at the 90th percentile. The Mac job takes about 34 minutes, 28 of them UI tests (the
motion, art and memory-journey classes about 20, the smoke classes about 8). The Linux groups finish well
before it. Older measurements (1 Nov, before the Linux groups split, ADR-684) are in the git history of this file.

**Timings measured 15 Nov 2026** (job logs, before decision `2026-11-15-faster-mac-ci`): a pull request's `ios-build`
waited 9.5 minutes for a Mac, then ran 28.7 (package tests 3, build 5, unit tests 5 of which 3.5 were the simulator's
first boot, UI smoke tests 14.5; run 43716467848). A push to `main` ran 70.5 (UI tests 35, Release build 18.5;
run 43715540139). The slowest UI tests: `MemoryJourneyTests.testApprovedJourneyCorrectionRetainsOriginalAfterRestart`
269 s and `MotionRideTests.testHeRidesTheMemoriesListAndAPageCoversHimInPlace` 171 s.

**Cost:** the repository is public, so standard hosted Actions runners are free (ADR-543). If it goes private
again, a Mac run costs about $2 to $3 (about $0.062 a minute in October 2026).

**When jobs end in seconds with no logs** (no runner assigned, `runner_id: 0`, both jobs), GitHub is
refusing to start them for the account: it happened on 10–11 October and again from 16 October. The
reason is shown only as a banner on the run page, not in the API. For a private repo it is usually
Actions billing: included minutes used up, a budget reached, or a failed payment (GitHub Settings →
Billing and licensing → Usage, Budgets and alerts, Payment information). Less often, an Actions policy
blocks the actions used (repo Settings → Actions → General). While it lasts, every iOS build is a manual
Mac build.

## Layout

```
DoddyApp/                    the iPhone and iPad app (SwiftUI): App/, Features/ (one folder per feature, 60 of them;
                             the map is docs/platforms/iphone.md), DesignSystem/, Infrastructure/, Intents/, Resources/
                             (string catalogs generated from l10n/, asset catalog, PrivacyInfo.xcprivacy)
Shared/                      code built into the app and its extensions: Live Activity, island art, widget snapshot, intents
DoddyWidgets/ DoddyShare/    Home and Lock Screen widgets, controls and Live Activities; "Save to Doddy" in the Share Sheet
DoddyNotificationContent/    the expanded view of a long-pressed note reminder notification (ADR-786)
DoddyTests/ DoddyUITests/    the app's unit tests and UI tests (run by the hosted Mac job)
Packages/DoddyCore/          the shared Swift package, no UI, tested on Linux and macOS
  Sources/DoddyCore/           the app's rules: voice tools, memory, lists, plans, shopping, privacy, motion and more
  Sources/DoddyPersistence/    the on-device SQLite database (GRDB, FTS5); migrations in DoddyDatabase.swift
  Sources/DoddyDesignTokens/   colour tokens and contrast maths (no SwiftUI)
project.yml                  XcodeGen spec for the app (the source of truth for Doddy.xcodeproj)
project-iphone.yml           the same app with no entitlements, for a free Apple team
Config/                      Info.plists and entitlements for each target
ci_scripts/                  Xcode Cloud's scripts (TestFlight builds)
voice-agent/                 the voice agents' prompt, tools and settings (main, phone/, task-call/)
backend/                     the main server `doddy` (Node/TypeScript): accounts, connected apps, documents, Doddy Web
web/                         Doddy Web, the browser app (Vite, React), served by backend/
server/messaging/            the messaging server `doddy-messaging` (Node/TypeScript, Postgres)
server/voice-token/          the voice token server (Vercel)
gateway/                     an older assistant gateway, unused by the app since 22 Oct (ADR-586, ADR-587)
site/ blog/                  the website www.doddy.lol and its blog (Vercel)
l10n/                        translation tables for the app and the website
contracts/ schemas/fixtures/ JSON examples shared by the servers' tests and the Swift tests
tools/                       generators (catalogs, site pages, blog, web assets, tokens) and the secrets tool
scripts/                     ci.sh and the checks it runs, regen.sh
docs/                        status, platform pages, decisions, plans, research (docs/platforms/README.md maps the code)
design/ assets/              design references and brand files
DoddyWatch*/ DoddyMac*/      Apple Watch and Mac apps: paused, not built (ADR-572)
reference/ prompts/          the October 2026 pack's research and prompts: history, not instructions
```

## Secrets and signing

None are committed, and the app carries none: provider keys live on the servers. Each server lists the names of
the variables it needs in its README and its `.env.example`; for local runs keep values in ignored files such as
`backend/.env.local`, or use 1Password as below.

**1Password (ADR-493).**
- **The record:** project secrets are recorded in 1Password. `secrets/manifest.json` lists each one and its hosts, and each service's `.env.op` holds 1Password references only.
- **Local runs:** `npm run start:op` (backend, messaging server) or `op run --env-file=.env.op -- <command>`.
- **Hosts:** the owner pushes changes with `tools/secrets/sync.mjs` (dry run by default; `--apply` needs the plan's code).
- **Checks:** `node tools/secrets/sync.mjs check` and `node --test "tools/secrets/test/*.test.mjs"` run in `scripts/ci.sh`. They need no 1Password account and no network.
- **Guide:** `docs/security/SECRETS_1PASSWORD.md`. No signing team, provider key, token or production identifier is committed;
`DEVELOPMENT_TEAM` is blank (choose your own team in Xcode to run on a device). The bundle identifier
`com.bienos.doddy2.dev` is **Doddy Beta**, the TestFlight app (ADR-812); the production identifier isn't registered
yet (`docs/OWNER_QUEUE.md`, item 21).

**App Group (on since 2026-10-11, owner has a paid Apple Developer account).** The widgets (ADR-219), "Save to
Doddy" in the Share Sheet (ADR-311) and the parking widget (ADR-315) share a folder, the App Group
`group.<bundle identifier>` (`group.com.bienos.doddy2.dev` by default). `project.yml` signs the app, the widget
extension and the share extension with it (the paused Watch targets, ADR-572, are in `project-watch.yml`; the
notification content extension, ADR-786, has no entitlements and needs only a team). Choose
your team in Xcode for each target; automatic signing adds the App Groups capability and registers the group.
If you also use push, set `DODDY_APP_ENTITLEMENTS = Config/Doddy-Push-AppGroup.entitlements`. For a free Apple
team, use `make project-iphone`: it sets `DODDY_APP_ENTITLEMENTS`, `DODDY_WIDGET_ENTITLEMENTS` and
`DODDY_SHARE_ENTITLEMENTS` to `""` and leaves the widgets and the share extension out (`project-iphone.yml`).

## Doddy's server (`backend/`) on your own computer

`backend/` is the server the app calls `doddy` (Render). It signs the phone in, runs the online-account tools through
Composio (Gmail, Outlook, Google Calendar, Drive, Notion, Todoist: anything that changes something waits for the
person's tap on the exact card), web search, Claude's answers, quick web research (`research_now`: Claude with
Anthropic's own web search and web fetch; tested offline against a fake Anthropic API in `backend/test/research-now.test.ts`),
the trip planner by voice (`plan_trip`: the Trips planner's model step and Kiwi.com search in one call; tested offline with
stand-ins for both in `backend/test/plan-trip.test.ts`; like `find_flights` it answers "not set up" without
`FLIGHT_SEARCH_ENABLED=1`, so it doesn't run in mock mode) and the documents Doddy makes, account deletion, and Doddy Web (`docs/platforms/web.md`). On your own computer it starts in **mock mode**: demo data, no keys, a "Demo
server" banner. Live mode refuses to start while a setting it needs is missing, and never falls back to demo data.

It began on 9 Oct as a read-only Google Calendar view, which a Debug build still has (below). Background:
[IMPLEMENTATION_STATUS](docs/integrations/IMPLEMENTATION_STATUS.md) ·
[plan](docs/integrations/COMPOSIO_INTEGRATION_PLAN.md) · [capability matrix](docs/integrations/PROVIDER_CAPABILITY_MATRIX.md) ·
[security](docs/integrations/SECURITY_AND_PERMISSIONS.md) · [online accounts](docs/integrations/ONLINE_ACCOUNTS.md).

### Prerequisites
| Need | For |
|---|---|
| Node.js ≥ 22.22.3 (`@composio/core`'s minimum; Render uses Node 22) | `backend/` (Postgres; PGlite in tests, ADR-525) |
| Composio account, Google account, HTTPS URL | live mode only |

### Commands
```sh
cd backend
npm ci                    # installs the pinned versions from package-lock.json
npm run typecheck         # type-checks against the installed @composio/core declarations
npm test                  # builds, then 860 offline tests (14 Nov 2026, about 9 minutes here); no secrets, no network
npm run build && npm start   # mock mode on http://127.0.0.1:8787 (default; no secrets)
```
`scripts/ci.sh --only backend` runs the same install, type-check and tests.

### Changing the backend's database schema
The schema is made by numbered SQL files in `backend/migrations/` (decision `2026-12-05-backend-migrations`). At every
start, before it listens, the server applies the files not yet recorded in `doddy_backend.schema_migrations`, in name
order, each in its own transaction, under a session advisory lock (key 4242002; the messaging server's is 4242001), then
runs the row level security guards (`SCHEMA_GUARDS` in `src/store.ts`). A migration statement waits at most 10 s for a
table lock (`lock_timeout`) and has no statement time limit; a start that can't get a lock fails whole and the next start
tries again. Every test store goes through the same runner.

To change the schema, add `backend/migrations/NNN_short_name.sql` with the next number (lowercase, underscores), and
append its name and SHA-256 (`sha256sum backend/migrations/NNN_short_name.sql`) to `FROZEN` in
`backend/test/migrationsFrozen.test.ts` in the same commit. Never edit, rename or remove a merged file. Plain SQL, any
number of statements (DO blocks included); no `BEGIN`/`COMMIT` of your own. Prefer changes that take short locks: a new
table or a nullable column, not a rewrite of a large table. A first deploy after it logs one line,
`{"event":"db_migrations_applied","applied":["NNN_short_name.sql"]}`.

### Mock walkthrough of the first calendar view (no accounts, Debug build)
1. `cd backend && npm run build && npm start` — prints `MOCK MODE … tokens: dev-user-a, dev-user-b`.
2. Run a Debug build in the iOS Simulator. Settings › Advanced › **Connected Apps server (development)**: address
   `http://localhost:8787`, session token `dev-user-a` (stored in the Keychain).
3. In the same section, **Connected Apps** › Connect Google Calendar → Continue → **Connect demo calendar**. No Google
   page is shown; the screen says **Demo data — Google Calendar is not connected**.
4. **Tomorrow's events** → three made-up events, source, checked time, receipt. Tap **Save** on one to keep it as a memory.
5. **Disconnect** → events disappear; reads are refused.

Without the backend you can drive the same flow with curl, e.g.
`curl -H 'authorization: Bearer dev-user-a' http://127.0.0.1:8787/v1/connected-apps/google-calendar`.

### Live configuration (a human completes Google consent)
1. In a **development** Composio project, create a Google Calendar auth config with scopes
   `https://www.googleapis.com/auth/calendar.events.readonly` (own Google OAuth client preferred). Note: Google
   OAuth "Testing" mode limits who can consent; public use may need Google verification.
2. Pin the toolkit version; expose the backend over HTTPS; enable the OAuth callback verifier at
   `<public URL>/v1/oauth/verify` (recommended).
3. `cp backend/.env.example backend/.env.local`, fill it in (`DODDY_MODE=live`, `DODDY_AUTH_MODE=signed`,
   `DODDY_SESSION_SIGNING_KEY=$(openssl rand -base64 32)`, Composio values). The server **refuses to start** if
   anything is missing; it never falls back to demo data. Files Doddy makes, kept memory and the Messages copy are
   stored encrypted and need `DODDY_MEMORY_KEY=$(openssl rand -base64 32)`; without it they say "not set up"
   (decision `2026-11-12-documents-at-rest`).
4. `npm run build && npm run start:env`; mint a device token with
   `node --env-file=.env.local dist/src/mintSession.js` and paste it in the app.
5. Connect from the app, read tomorrow, then optionally `npm run live-check` (read-only; prints counts only; it
   also needs `DODDY_LIVE_CHECK_USER_ID` and `DODDY_LIVE_CHECK_TIME_ZONE`, or it prints NOT RUN and exits 2).
6. **Disconnect** in the app. It blocks reads immediately and asks Composio to revoke and delete the connection; if that
   can't be confirmed the app says so — disconnect again or remove access in your Google Account.

### Flights (decision `2026-11-11-flights-kiwi-search-duffel-booking`)
Live mode only, each part off by default: `FLIGHT_SEARCH_ENABLED=1` (Kiwi.com's public MCP server, no key),
`DUFFEL_ACCESS_TOKEN=duffel_test_…` (Duffel search), and `FLIGHT_BOOKING_ENABLED=1` (Duffel test bookings; the server
refuses to book with a live key). Offline tests: `cd backend && npm run build && node --test dist/test/flights.test.js`
(fake Kiwi and Duffel clients; no network, no key).

Shop search (`find_products`, `backend/src/products/`): live mode only. `ALLEGRO_CLIENT_ID` and `ALLEGRO_CLIENT_SECRET` (both or neither; `ALLEGRO_ENVIRONMENT=sandbox` for Allegro's sandbox) turn on Allegro's offer search, which Allegro opens only to applications it verified; Shopify's catalog (Shop MCP) needs no key. Tests: `backend/test/products.test.ts` (fakes, no network).

### Troubleshooting
| Symptom | Likely cause |
|---|---|
| "Not set up" on Connected Apps | No server address or session token in Settings |
| "Doddy's server didn't accept this device's session" | Wrong/expired token, or a dev token against a `signed` server |
| "Needs attention" after connecting | Granted access isn't provably read-only (auth config scopes too broad, or scopes not reported). Fix the auth config and reconnect |
| Simulator can't reach `http://localhost:8787` | App Transport Security may block plain http (unverified); use an HTTPS tunnel |
| `Not starting. …` (one line for each problem) | Read the named settings; values are never printed. On a live server that is not on loopback, `docs/integrations/DEPLOY_RENDER.md` "Production rules" lists what each setting has to be |

### Messages local actions

Run `scripts/test_messages_model.sh` for pending-action/one-shot/account/cancellation behavior; `swift test --package-path Packages/DoddyCore --filter "LocalMessageActionTests|ServerAssistantClientTests"` for the allowlist, wire opt-in and compatibility fallback. The iOS `DeviceMessageActionsTests` uses in-memory SQLite for typed notes/lists, private-list exclusion, consent and stale-scope guards; it never writes EventKit. `server/messaging`: `npm test` with a disposable `TEST_DATABASE_URL` runs the real route and a local model stand-in, including opt-in/legacy behavior. No external model keys are needed. On a physical phone check reminder permission denial, allow, connection/Pause-all changes, duplicate/read-back and notifications; also test relative dates across DST and the deployed server with the eight user intents.
