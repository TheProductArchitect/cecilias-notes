#!/usr/bin/env bash
#
# Scripts/comms-e2e.sh — real-radio device-to-device test.
#
# Boots an iPad and an iPhone simulator side by side, launches the
# Debug app on both with CommsTestHarness args (shared pairing key +
# each other's peer name), lets them talk over real
# MultipeerConnectivity (host loopback Bonjour) for ~60 s, then pulls
# each side's Documents/comms-e2e.jsonl and asserts what arrived.
#
# Results print as XCTest-style lines so Scripts/test-ledger.py tracks
# them (target "CommsE2E"); settled checks are reported but the script
# always runs as one unit (it's ~2 minutes).
#
# Usage: Scripts/comms-e2e.sh            (auto-picks iPad Pro + iPhone)
#   CN_COMMS_A=<udid> CN_COMMS_B=<udid> Scripts/comms-e2e.sh
#
set -uo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

BUNDLE=app.ceciliasnotes
PROJECT="CeciliasNotes/CeciliasNotes.xcodeproj"
DD="${HOME}/Library/Caches/CeciliasNotes-verify/ios"
APP="$DD/Build/Products/Debug-iphonesimulator/CeciliasNotes.app"
LOGDIR=".verify/logs"; mkdir -p "$LOGDIR"
RUN="$LOGDIR/comms-e2e-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$RUN"

pick() {  # $1 = name prefix
    xcrun simctl list devices available | python3 -c '
import re, sys
prefix, rt, best = sys.argv[1], None, []
for line in sys.stdin:
    m = re.match(r"^-- iOS ([\d.]+) --", line.strip())
    if m: rt = tuple(int(x) for x in m.group(1).split(".")); continue
    s = line.strip()
    if rt and rt >= (26, 4) and s.startswith(prefix):
        u = re.search(r"\(([0-9A-F-]{36})\)", s)
        if u: best.append((rt, "Pro" in s, u.group(1)))
best.sort(reverse=True)
print(best[0][2] if best else "")' "$1"
}
A="${CN_COMMS_A:-$(pick iPad)}"
B="${CN_COMMS_B:-$(pick iPhone)}"
[[ -n "$A" && -n "$B" ]] || { echo "need an iPad and an iPhone sim on iOS >= 26.4" >&2; exit 1; }
echo "devices: A=$A  B=$B"

echo "▶ build (Debug, simulator)"
xcodebuild -project "$PROJECT" -scheme CeciliasNotes -configuration Debug \
    -destination "platform=iOS Simulator,id=$A" -derivedDataPath "$DD" build \
    >"$RUN/build.log" 2>&1 || { echo "build FAILED — $RUN/build.log"; grep -E "error:" "$RUN/build.log" | head; exit 1; }

for U in "$A" "$B"; do
    xcrun simctl boot "$U" 2>/dev/null
    xcrun simctl bootstatus "$U" -b >/dev/null
    xcrun simctl terminate "$U" "$BUNDLE" 2>/dev/null
    xcrun simctl keychain "$U" reset   # drop pairing keys from earlier runs
    xcrun simctl install "$U" "$APP"
done

container() { xcrun simctl get_app_container "$1" "$BUNDLE" data; }
events() { cat "$(container "$1")/Documents/comms-e2e.jsonl" 2>/dev/null; }
wait_event() {  # $1 udid, $2 event, $3 timeout s
    local end=$(( $(date +%s) + $3 ))
    while (( $(date +%s) < end )); do
        events "$1" | grep -q "\"event\":\"$2\"" && return 0
        sleep 1
    done
    return 1
}

echo "▶ probe peer names"
for U in "$A" "$B"; do xcrun simctl launch "$U" "$BUNDLE" -CNCommsProbe YES >/dev/null; done
for U in "$A" "$B"; do wait_event "$U" probe 30 || { echo "probe timed out on $U"; exit 1; }; done
name() { events "$1" | python3 -c 'import json,sys; print(next(json.loads(l)["local"] for l in sys.stdin if "\"probe\"" in l))'; }
NA=$(name "$A"); NB=$(name "$B")
echo "peer names: A='$NA'  B='$NB'"
[[ "$NA" != "$NB" ]] || { echo "both sims report the same peer name '$NA' — pick two different device models"; exit 1; }
for U in "$A" "$B"; do xcrun simctl terminate "$U" "$BUNDLE"; done

KEY=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
echo "▶ run harness (~60 s)"
xcrun simctl launch "$A" "$BUNDLE" -CNCommsKey "$KEY" -CNCommsRemote "$NB" -CNCommsTag ipad >/dev/null
xcrun simctl launch "$B" "$BUNDLE" -CNCommsKey "$KEY" -CNCommsRemote "$NA" -CNCommsTag iphone >/dev/null
for U in "$A" "$B"; do wait_event "$U" done 120 || echo "warning: $U never logged done (crash or hang?)"; done

events "$A" >"$RUN/ipad.jsonl"; events "$B" >"$RUN/iphone.jsonl"
for U in "$A" "$B"; do xcrun simctl terminate "$U" "$BUNDLE" 2>/dev/null; done

echo "▶ assert"
python3 - "$RUN/ipad.jsonl" "$RUN/iphone.jsonl" <<'EOF' | tee "$RUN/results.log"
import json, sys
def load(p):
    return [json.loads(l) for l in open(p) if l.strip()]
sides = {"ipadReceives": load(sys.argv[1]), "iphoneReceives": load(sys.argv[2])}
ok_all = True
def check(cls, name, ok, detail):
    global ok_all
    ok_all &= ok
    print(f"Test Case '-[CommsE2E.{cls} {name}]' {'passed' if ok else 'failed'} ({detail})")
for cls, ev in sides.items():
    recv = lambda e: [x for x in ev if x["event"] == e]
    connected = any(x["event"] == "state" and (x["adv"] or x["brw"]) for x in ev)
    ink = recv("recv.live-ink")
    lanes = sorted({int(x["seq"]) // 1000 for x in ink})
    check(cls, "test_connects", connected, f"state changes: {len(recv('state'))}")
    check(cls, "test_liveInk_arrives", bool(ink), f"{len(ink)} received, sender lanes {lanes}")
    check(cls, "test_liveInk_payloadIntact", bool(ink) and all(x["bytes"] == 512 for x in ink),
          f"sizes {sorted({x['bytes'] for x in ink})}")
    check(cls, "test_notebookChanged_arrives", bool(recv("recv.notebook-changed")),
          f"{len(recv('recv.notebook-changed'))} received")
    check(cls, "test_file_arrives", bool(recv("recv.file")), f"{len(recv('recv.file'))} received")
    check(cls, "test_noCrash", any(x["event"] == "done" for x in ev), "harness reached done")
    # Self-pairing guard: a device must never appear in its own sessions,
    # and must never receive its own hints (each hint is sent once per
    # connected session, so the remote's count is exact, never inflated).
    local = next(x["local"] for x in ev if x["event"] == "start")
    selfLinked = any(local in (x["adv"] + x["brw"]) for x in ev if x["event"] == "state")
    check(cls, "test_neverPairsWithItself", not selfLinked, f"local={local!r}")
    own = {x["notebookId"] for x in ev if x["event"] == "send.notebook-changed"}
    echoes = [x for x in recv("recv.notebook-changed") if x["notebookId"] in own]
    check(cls, "test_noOwnHintEcho", not echoes, f"{len(echoes)} own hints echoed back")
print("COMMS E2E:", "PASS" if ok_all else "FAIL")
sys.exit(0 if ok_all else 1)
EOF
rc=${PIPESTATUS[0]}
python3 Scripts/test-ledger.py record "$RUN/results.log"
echo "artifacts: $RUN"
exit "$rc"
