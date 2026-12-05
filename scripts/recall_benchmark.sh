#!/usr/bin/env bash
# Recall benchmark (OP-016 / OP-008, ADR-249). Runs RecallBenchmarkTests against the real SQLite
# store and writes the reports: docs/quality/RECALL_BENCHMARK.md (test set v1: finding a note) and
# docs/quality/RECALL_BENCHMARK_V2.md (test set v2: knowledge updates, time questions, answers over
# two notes, questions with no answer). Each report also has the hybrid recall run (off in the app; Linux test
# embedder, not Apple's on-device model) next to the word search.
#
#   scripts/recall_benchmark.sh                     check against the baselines, write the reports
#   scripts/recall_benchmark.sh --update-baseline   also rewrite docs/quality/evals/recall_baseline_v1.json,
#                                                   recall_baseline_v2.json and their *_hybrid.json (only on purpose,
#                                                   after an improvement or a corpus change, and commit
#                                                   the reports with them)
set -euo pipefail
cd "$(dirname "$0")/.."

export DODDY_RECALL_REPORT="$PWD/docs/quality/RECALL_BENCHMARK.md"
export DODDY_RECALL_REPORT_V2="$PWD/docs/quality/RECALL_BENCHMARK_V2.md"
if [ "${1:-}" = "--update-baseline" ]; then export DODDY_RECALL_UPDATE_BASELINE=1; fi

flags=()
# Ubuntu's system SQLite lacks the snapshot API GRDB enables by default (same as scripts/ci.sh).
# --allow-shlib-undefined: see scripts/ci.sh (swift-crypto in the Linux test link, ADR-222).
if [ "$(uname)" = "Linux" ]; then flags=(-Xswiftc -DSQLITE_DISABLE_SNAPSHOT -Xlinker --allow-shlib-undefined); fi
swift test --package-path Packages/DoddyCore ${flags[@]+"${flags[@]}"} --filter RecallBenchmarkTests
echo "Reports: docs/quality/RECALL_BENCHMARK.md, docs/quality/RECALL_BENCHMARK_V2.md"
