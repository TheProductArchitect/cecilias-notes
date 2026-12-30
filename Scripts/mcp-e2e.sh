#!/bin/bash
# Real MCP server <-> real app importer/exporter, via a shared folder.
# usage: mcp-e2e.sh <simulator udid> [derived data path]
set -u
cd "$(dirname "$0")/.."
export MCP_REPO="${MCP_REPO:-$(cd .. && pwd)/cecilias-notes-mcp}"
ROOT=/tmp/cn-mcp-e2e; DD="${2:-$HOME/Library/Caches/CeciliasNotes-verify/ios}"
[ -f "$MCP_REPO/dist/index.js" ] || { echo "build the server first: npm run build in $MCP_REPO"; exit 2; }
rm -rf "$ROOT"; mkdir -p "$ROOT/container"; trap 'rm -rf "$ROOT"' EXIT
LOG=$(mktemp)
xcodebuild -project CeciliasNotes/CeciliasNotes.xcodeproj -scheme CeciliasNotes \
  -destination "platform=iOS Simulator,id=$1" -derivedDataPath "$DD" -parallel-testing-enabled NO \
  -only-testing:CeciliasNotesTests/MCPServerRoundTripTests test > "$LOG" 2>&1 & APP=$!
node Scripts/mcp-e2e.mjs & NODE=$!
wait $APP; APPRC=$?
# The app side is done; if the server side is still waiting it always will be.
( sleep 5; kill $NODE 2>/dev/null ) & wait $NODE; SERVER=$?
grep -E "error:|Test Case .*(passed|failed|skipped)" "$LOG" | cut -c1-300 | sort -u
if [ $SERVER = 0 ] && [ $APPRC = 0 ] && grep -q "Test Case .*passed" "$LOG"; then echo "MCP E2E: PASS"; else echo "MCP E2E: FAIL (log $LOG)"; exit 1; fi
