#!/usr/bin/env bash
#
# Scripts/comms-e2e-mac.sh — real-radio Mac <-> iPad test.
#
# Same harness and assertions as comms-e2e.sh, but side B is the Debug
# Mac app (built unsigned) running on this Mac, talking to an iPad
# simulator over real MultipeerConnectivity.
#
# Safety: the unsigned Debug Mac app shares the `app.ceciliasnotes`
# defaults domain and the login keychain with the user's real Mac
# install. The harness restores what it changes when it finishes; this
# script ALSO snapshots the multipeer-enabled flag and the test keychain
# item first and an EXIT trap puts them back even if the app crashes.
# The harness log goes to .verify/, never ~/Documents.
#
set -uo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

BUNDLE=app.ceciliasnotes
DOMAIN=app.ceciliasnotes
ENABLED_KEY=ceciliasnotes.multipeer.enabled
KC_SERVICE=app.ceciliasnotes.multipeer.sharedKey
PROJECT="CeciliasNotes/CeciliasNotes.xcodeproj"
IOS_DD="${HOME}/Library/Caches/CeciliasNotes-verify/ios"
MAC_DD="${HOME}/Library/Caches/CeciliasNotes-verify/mac-e2e"
IOS_APP="$IOS_DD/Build/Products/Debug-iphonesimulator/CeciliasNotes.app"
RUN="$(pwd)/.verify/logs/comms-e2e-mac-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN"
MAC_LOG="$RUN/mac.jsonl"

A="${CN_COMMS_A:-9F9D138B-F362-4C5B-A12C-321C0DA381AB}"   # iPad Pro 11-inch (M5)

# ---- snapshot user state, restore on any exit ----
PRIOR_ENABLED=$(defaults read "$DOMAIN" "$ENABLED_KEY" 2>/dev/null || echo "__unset__")
STREAK_KEY=ceciliasnotes.swiftdata.dirtyLaunchStreak
PRIOR_STREAK=$(defaults read "$DOMAIN" "$STREAK_KEY" 2>/dev/null || echo "__unset__")
HERMETIC="$RUN/hermetic-root"; mkdir -p "$HERMETIC"
MAC_PID=""
IPAD_NAME=""
KC_PREEXISTED=1
cleanup() {
    [[ -n "$MAC_PID" ]] && kill "$MAC_PID" 2>/dev/null
    if [[ "$PRIOR_ENABLED" == "__unset__" ]]; then
        defaults delete "$DOMAIN" "$ENABLED_KEY" 2>/dev/null
    else
        defaults write "$DOMAIN" "$ENABLED_KEY" -bool "$([[ $PRIOR_ENABLED == 1 ]] && echo true || echo false)"
    fi
    # Crash-detection counter: a crashed test launch must never push the
    # user's real app into its CloudKit-off fallback (streak >= 2).
    if [[ "$PRIOR_STREAK" == "__unset__" ]]; then
        defaults delete "$DOMAIN" "$STREAK_KEY" 2>/dev/null
    else
        defaults write "$DOMAIN" "$STREAK_KEY" -int "$PRIOR_STREAK"
    fi
    if [[ -n "$IPAD_NAME" && "$KC_PREEXISTED" == 0 ]]; then
        security delete-generic-password -s "$KC_SERVICE" -a "$IPAD_NAME" >/dev/null 2>&1
    fi
    xcrun simctl terminate "$A" "$BUNDLE" 2>/dev/null
    echo "restored: $STREAK_KEY -> $(defaults read "$DOMAIN" "$STREAK_KEY" 2>/dev/null || echo unset), $ENABLED_KEY -> $(defaults read "$DOMAIN" "$ENABLED_KEY" 2>/dev/null || echo unset), test keychain item removed"
}
trap cleanup EXIT

echo "▶ build iOS (sim) + Mac (unsigned)"
xcodebuild -project "$PROJECT" -scheme CeciliasNotes -configuration Debug \
    -destination "platform=iOS Simulator,id=$A" -derivedDataPath "$IOS_DD" build \
    >"$RUN/build-ios.log" 2>&1 || { echo "iOS build FAILED — $RUN/build-ios.log"; exit 1; }
xcodebuild -project "$PROJECT" -scheme CeciliasNotesMac -configuration Debug \
    -destination "platform=macOS" -derivedDataPath "$MAC_DD" CODE_SIGNING_ALLOWED=NO build \
    >"$RUN/build-mac.log" 2>&1 || { echo "Mac build FAILED — $RUN/build-mac.log"; grep -E "error:" "$RUN/build-mac.log" | head; exit 1; }
MAC_APP=$(find "$MAC_DD/Build/Products/Debug" -maxdepth 1 -name "*.app" | head -1)
MAC_BIN="$MAC_APP/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$MAC_APP/Contents/Info.plist")"
[[ -x "$MAC_BIN" ]] || { echo "Mac binary not found"; exit 1; }

xcrun simctl boot "$A" 2>/dev/null; xcrun simctl bootstatus "$A" -b >/dev/null
xcrun simctl terminate "$A" "$BUNDLE" 2>/dev/null
xcrun simctl keychain "$A" reset
xcrun simctl install "$A" "$IOS_APP"

ipad_events() { cat "$(xcrun simctl get_app_container "$A" "$BUNDLE" data)/Documents/comms-e2e.jsonl" 2>/dev/null; }
wait_for() {  # $1 = command printing events, $2 event, $3 timeout
    local end=$(( $(date +%s) + $3 ))
    while (( $(date +%s) < end )); do $1 | grep -q "\"event\":\"$2\"" && return 0; sleep 1; done
    return 1
}
mac_events() { cat "$MAC_LOG" 2>/dev/null; }
peer_name() { python3 -c 'import json,sys; print(next(json.loads(l)["local"] for l in sys.stdin if "\"probe\"" in l))'; }

echo "▶ probe peer names"
xcrun simctl launch "$A" "$BUNDLE" -CNCommsProbe YES >/dev/null
"$MAC_BIN" -CNHermeticRoot "$HERMETIC" -CNCommsProbe YES -CNCommsLog "$MAC_LOG" >"$RUN/mac-stdout.log" 2>&1 &
MAC_PID=$!
wait_for ipad_events probe 30 || { echo "iPad probe timed out"; exit 1; }
wait_for mac_events probe 30 || { echo "Mac probe timed out"; exit 1; }
IPAD_NAME=$(ipad_events | peer_name); MAC_NAME=$(mac_events | peer_name)
echo "peer names: iPad='$IPAD_NAME'  Mac='$MAC_NAME'"
kill "$MAC_PID" 2>/dev/null; wait "$MAC_PID" 2>/dev/null; MAC_PID=""
xcrun simctl terminate "$A" "$BUNDLE"
security find-generic-password -s "$KC_SERVICE" -a "$IPAD_NAME" >/dev/null 2>&1 || KC_PREEXISTED=0
rm -f "$MAC_LOG"

KEY=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
echo "▶ run harness (~60 s)"
xcrun simctl launch "$A" "$BUNDLE" -CNCommsKey "$KEY" -CNCommsRemote "$MAC_NAME" -CNCommsTag ipad >/dev/null
"$MAC_BIN" -CNHermeticRoot "$HERMETIC" -CNCommsKey "$KEY" -CNCommsRemote "$IPAD_NAME" -CNCommsTag mac -CNCommsLog "$MAC_LOG" \
    >"$RUN/mac-stdout.log" 2>&1 &
MAC_PID=$!
wait_for ipad_events done 120 || echo "warning: iPad never logged done"
wait_for mac_events done 120 || echo "warning: Mac never logged done (crash, hang, or local-network prompt?)"
ipad_events >"$RUN/ipad.jsonl"

echo "▶ assert"
python3 - "$RUN/ipad.jsonl" "$MAC_LOG" <<'EOF' | tee "$RUN/results.log"
import json, sys
def load(p):
    try: return [json.loads(l) for l in open(p) if l.strip()]
    except FileNotFoundError: return []
sides = {"ipadFromMac": load(sys.argv[1]), "macFromIpad": load(sys.argv[2])}
ok_all = True
def check(cls, name, ok, detail):
    global ok_all
    ok_all &= ok
    print(f"Test Case '-[CommsE2EMac.{cls} {name}]' {'passed' if ok else 'failed'} ({detail})")
for cls, ev in sides.items():
    recv = lambda e: [x for x in ev if x["event"] == e]
    ink = recv("recv.live-ink")
    check(cls, "test_connects", any(x["event"] == "state" and (x["adv"] or x["brw"]) for x in ev),
          f"state changes: {len(recv('state'))}")
    check(cls, "test_liveInk_arrives", bool(ink), f"{len(ink)} received, lanes {sorted({int(x['seq'])//1000 for x in ink})}")
    check(cls, "test_liveInk_payloadIntact", bool(ink) and all(x["bytes"] == 512 for x in ink),
          f"sizes {sorted({x['bytes'] for x in ink})}")
    check(cls, "test_notebookChanged_arrives", bool(recv("recv.notebook-changed")),
          f"{len(recv('recv.notebook-changed'))} received")
    check(cls, "test_file_arrives", bool(recv("recv.file")), f"{len(recv('recv.file'))} received")
    check(cls, "test_noCrash", any(x["event"] == "done" for x in ev), "harness reached done")
    starts = [x for x in ev if x["event"] == "start"]
    local = starts[0]["local"] if starts else "?"
    check(cls, "test_neverPairsWithItself",
          bool(starts) and not any(local in (x["adv"] + x["brw"]) for x in ev if x["event"] == "state"),
          f"local={local!r}")
print("COMMS E2E MAC:", "PASS" if ok_all else "FAIL")
sys.exit(0 if ok_all else 1)
EOF
rc=${PIPESTATUS[0]}
python3 Scripts/test-ledger.py record "$RUN/results.log"
echo "artifacts: $RUN"
exit "$rc"
