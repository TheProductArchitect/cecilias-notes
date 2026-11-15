#!/bin/zsh
# Usage: Scripts/crawl.sh <udid> <test_method> [more methods...]
# Runs the opt-in UI crawler (CrawlUITests) outside the settle ledger.
set -u
UDID="$1"; shift
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="$HOME/Library/Caches/CeciliasNotes-verify${CRAWL_CACHE_SUFFIX:-}"
mkdir -p "$ROOT/.verify/logs"
touch /tmp/cn-crawl-enabled
ONLY=()
for m in "$@"; do ONLY+=("-only-testing:CeciliasNotesUITests/CrawlUITests/$m"); done
LOG="$ROOT/.verify/logs/crawl-$(date +%Y%m%d-%H%M%S).log"
xcodebuild -project "$ROOT/CeciliasNotes/CeciliasNotes.xcodeproj" -scheme CeciliasNotes -configuration Debug \
  -destination "platform=iOS Simulator,id=$UDID" -parallel-testing-enabled NO \
  "${ONLY[@]}" -derivedDataPath "$CACHE/ios" test >"$LOG" 2>&1
RC=$?
echo "exit=$RC log=$LOG"
grep -E "error:|Test case .* (passed|failed)|\*\* TEST" "$LOG" | cut -c1-220 | tail -12
