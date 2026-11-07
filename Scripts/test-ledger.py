#!/usr/bin/env python3
"""Per-test pass ledger for Scripts/run-tests.sh.

A test that passes 3 times in a row is "settled": partial runs
(unit / ui / mac) skip it. A failure resets its streak to 0.
`run-tests.sh full` (or --force) ignores the ledger and runs everything.

  test-ledger.py record <log> [Target]     update streaks (Target needed for parallel-clone logs)
  test-ledger.py skip-args <Target>        -skip-testing: args for settled tests
  test-ledger.py status [Target]           streak table
  test-ledger.py reset [TestId-substring]  forget streaks (all, or matching)
  test-ledger.py quarantine <TestId> <why> skip a test that can't pass in this
                                           environment (not an app bug); --force runs it
  test-ledger.py release <TestId>          lift a quarantine

Ledger: .verify/ledger.json (untracked). Test id = Target/Class/method,
where Target carries a device suffix for non-default devices
("CeciliasNotesTests@iphone") so each device settles independently.
"""
import fcntl, json, os, re, sys, time

SETTLED = 3
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PATH = os.path.join(ROOT, ".verify", "ledger.json")
# Serial XCTest:   Test Case '-[Target.Class method]' passed
# Parallel clones: Test case 'Class.method()' passed on 'Clone 1 of …'
LINE = re.compile(r"Test [Cc]ase '-\[(\w+)\.(\w+) (\w+)\]' (passed|failed|skipped)")
CLONE = re.compile(r"Test [Cc]ase '(\w+)\.(\w+)\(\)' (passed|failed|skipped)")


def load():
    try:
        with open(PATH) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save(d):
    os.makedirs(os.path.dirname(PATH), exist_ok=True)
    tmp = PATH + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f, indent=1, sort_keys=True)
    os.replace(tmp, PATH)


def record(log, target=None):
    results = {}  # last verdict per test in this log (xcodebuild can echo twice)
    with open(log, errors="replace") as f:
        for line in f:
            m = LINE.search(line)
            if m:
                # A given target wins over the log's module name so a
                # per-device key ("CeciliasNotesTests@iphone") applies to
                # serial-format lines too.
                results["/".join((target or m.group(1), m.group(2), m.group(3)))] = m.group(4)
                continue
            m = CLONE.search(line)
            if m and target:
                results[f"{target}/{m.group(1)}/{m.group(2)}"] = m.group(3)
    d, now = load(), time.strftime("%Y-%m-%d %H:%M")
    newly = []
    for tid, verdict in results.items():
        e = d.setdefault(tid, {"streak": 0, "passes": 0, "fails": 0})
        # XCTSkip = not applicable on this device (e.g. drawing on iPhone):
        # mark n/a so it never shows as unsettled; it runs (and skips)
        # cheaply each time anyway.
        if verdict == "skipped":
            e["na"] = True
            e["last"] = now
            continue
        e.pop("na", None)
        ok = verdict == "passed"
        if ok:
            e["streak"] += 1
            e["passes"] += 1
            if e["streak"] == SETTLED:
                newly.append(tid)
        else:
            e["streak"] = 0
            e["fails"] += 1
        e["last"] = now
    save(d)
    p = sum(v == "passed" for v in results.values())
    f = sum(v == "failed" for v in results.values())
    sk = sum(v == "skipped" for v in results.values())
    print(f"ledger: {p} passed, {f} failed, {sk} n/a (skipped), {len(newly)} newly settled")


def settled(target=None):
    return sorted(t for t, e in load().items()
                  if (e["streak"] >= SETTLED or e.get("quarantine"))
                  and (target is None or t.startswith(target + "/")))


def main(argv):
    # Serialise read-modify-write across concurrent gate runs.
    os.makedirs(os.path.dirname(PATH), exist_ok=True)
    lock = open(PATH + ".lock", "w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    cmd = argv[1] if len(argv) > 1 else "status"
    arg = argv[2] if len(argv) > 2 else None
    if cmd == "record":
        record(arg, argv[3] if len(argv) > 3 else None)
    elif cmd == "skip-args":
        # Ledger keys may carry a device suffix ("Target@iphone"); xcodebuild
        # wants the bare target name.
        for t in settled(arg):
            tgt, rest = t.split("/", 1)
            print(f"-skip-testing:{tgt.split('@')[0]}/{rest}")
    elif cmd == "status":
        d = load()
        rows = sorted((t, e) for t, e in d.items() if arg is None or t.startswith(arg + "/"))
        for t, e in rows:
            mark = ("n/a" if e.get("na") else "QUARANT" if e.get("quarantine") else
                    "settled" if e["streak"] >= SETTLED else f"{e['streak']}/{SETTLED}")
            print(f"{mark:>8}  {t}  (pass {e['passes']}, fail {e['fails']}, last {e.get('last','')})")
        na = len([1 for _, e in rows if e.get("na")])
        print(f"{len([1 for _, e in rows if e['streak'] >= SETTLED])}/{len(rows) - na} settled ({na} n/a on this device)")
    elif cmd == "reset":
        d = load()
        d = {t: e for t, e in d.items() if arg and arg not in t}
        save(d)
        print("ledger reset" + (f" for *{arg}*" if arg else ""))
    elif cmd == "quarantine":
        d = load()
        d.setdefault(arg, {"streak": 0, "passes": 0, "fails": 0})["quarantine"] = " ".join(argv[3:]) or "env"
        save(d)
        print(f"quarantined {arg}")
    elif cmd == "release":
        d = load()
        d.get(arg, {}).pop("quarantine", None)
        save(d)
        print(f"released {arg}")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
