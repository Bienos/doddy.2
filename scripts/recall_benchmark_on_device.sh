#!/usr/bin/env bash
# Recall benchmark with Apple's on-device model (hybrid recall, docs/implementation/MEANING_SEARCH_STATUS.md).
# Runs test sets v1 and v2 through hybrid recall with Apple's NLContextualEmbedding, the embedder the app would use,
# and writes docs/quality/RECALL_BENCHMARK_ON_DEVICE.md: the same tables as the Linux benchmark
# (scripts/recall_benchmark.sh), the decision rule, a sweep over the similarity floor and margin, and how similar
# questions are to their notes. Measures only: changes no flag, threshold or baseline.
#
#   scripts/recall_benchmark_on_device.sh       on a Mac with macOS 14 or later and Swift 6 (Xcode 16 or later)
#
# The first run may download Apple's language model once (no note or question text is sent). It fails, with the
# reason, when no report was written (for example the model couldn't be downloaded); it never passes silently.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(uname)" != "Darwin" ]; then
  echo "This needs a Mac: Apple's on-device model (NaturalLanguage) doesn't exist on $(uname)." >&2
  echo "On Linux, scripts/recall_benchmark.sh runs the benchmark with the test embedder." >&2
  exit 1
fi

report="$PWD/docs/quality/RECALL_BENCHMARK_ON_DEVICE.md"
partial="$report.partial"
rm -f "$partial"
log="$(mktemp -t recall_on_device)"
trap 'rm -f "$partial" "$log"' EXIT

set +e
DODDY_RECALL_ON_DEVICE_REPORT="$partial" swift test --package-path Packages/DoddyCore \
  --filter RecallBenchmarkOnDeviceTests 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
set -e

if [ "$status" -ne 0 ] || [ ! -s "$partial" ]; then
  echo >&2
  echo "No report written: nothing was measured." >&2
  grep -E "skipped|XCTSkip|error:" "$log" | grep -v "^Test Suite" | tail -5 >&2 || true
  exit 1
fi
mv "$partial" "$report"
echo
echo "Report: docs/quality/RECALL_BENCHMARK_ON_DEVICE.md (send it, or commit it on a branch)."
