#!/usr/bin/env python3
# Aggregate a presteal-mode A/B (or any sweep batch) into a per-attempt table.
#
# Everything comes from each attempt's OWN payload log -- never from the
# launcher's verdict, and never from the device's live pstore (which belongs to
# whatever boot happened last).  Usage:
#     python presteal-mode-report.py sweep-2026-10-07_00*   [sweep-... ...]
import glob
import os
import re
import sys


def verdicts(dirpath):
    """{attempt_index: (verdict, panicsite)} from the batch's own sweep.csv.

    This is the only reliable panic signal: a panic is detected by the launcher
    watching boot_id, and the payload's own log simply stops mid-line.  The
    attempt's archived ramoops is NOT usable for this -- /sys/fs/pstore keeps the
    most recent record, so a non-panicking attempt inherits the previous boot's
    dump (that is how a1 of the B1 batch was nearly filed as 'died in W1').
    """
    out = {}
    path = os.path.join(dirpath, "sweep.csv")
    try:
        lines = open(path, errors="replace").read().splitlines()
    except OSError:
        return out
    for l in lines[1:]:
        f = l.split(",")
        if len(f) < 4:
            continue
        try:
            idx = int(f[2])
        except ValueError:
            continue
        out[idx] = (f[3], l.split('"')[1] if '"' in l else "-")
    return out


def one(path):
    try:
        s = open(path, errors="replace").read()
    except OSError:
        return None
    if "[spray]" not in s and "mcast route" not in s:
        return None
    # arm
    if "presteal=2)" in s:
        mode = "2"
    elif "presteal=1" in s:
        mode = "1"
    elif "order-2 pool" not in s and "UNMOVABLE seed" not in s:
        mode = "0"
    else:
        mode = "?"
    pool = re.search(r"pool\(held=(\d+) seed=(\d+) rel_pairs=(\d+)\)", s)
    fire = re.search(r"\[settle\] firing: \S+?=(\d+) \(calm<=(\d+)\) after (\d+)ms", s)
    stages = re.findall(r"=== ([A-Za-z0-9:_ .+-]+) ===", s)
    return dict(
        file=os.path.basename(path), dir=os.path.basename(os.path.dirname(path)),
        mode=mode,
        pool=(f"h{pool.group(1)}/s{pool.group(2)}/r{pool.group(3)}" if pool else "-"),
        settle=(f"{fire.group(1)}@{fire.group(3)}" if fire else "-"),
        w1="route won seq=1 walk#1" in s,
        w2="route won seq=1 walk#2" in s,
        w2b="W2b repair routed=1" in s,
        hit="-> HIT" in s,
        doors="[GLROOT] payload: doors open" in s,
        writes=len(re.findall(r"write LANDED", s)),
        last=(stages[-1].strip() if stages else "-"),
        lead=("uid=0" if re.search(r"lead_uid=0\b", s) else
              ("uid=2000" if re.search(r"lead_uid=2000", s) else "-")),
    )


def main(argv):
    files = []
    for a in argv:
        files.extend(sorted(glob.glob(os.path.join(a, "presteal*.log"))))
    vmap = {}
    for a in argv:
        for k, v in verdicts(a).items():
            vmap[(os.path.basename(a), k)] = v
    rows = []
    for f in files:
        if f.endswith(".native.log"):
            continue
        r = one(f)
        if not r:
            continue
        m = re.search(r"-a(\d+)\.log$", r["file"])
        r["verdict"], r["panicsite"] = vmap.get(
            (r["dir"], int(m.group(1)) if m else -1), ("?", "-"))
        rows.append(r)
    if not rows:
        print("no attempts found in", argv)
        return 1
    print(f"{'dir':<26}{'file':<20}{'md':<4}{'pool':<14}{'settle':<14}"
          f"{'W1':>3}{'W2':>3}{'W2b':>4}{'HIT':>4}{'w':>3}  verdict / pc")
    for r in rows:
        print(f"{r['dir']:<26}{r['file']:<20}{r['mode']:<4}{r['pool']:<14}"
              f"{r['settle']:<14}{int(r['w1']):>3}{int(r['w2']):>3}{int(r['w2b']):>4}"
              f"{int(r['hit']):>4}{r['writes']:>3}  {r['verdict']} {r['panicsite'][:34]}"
              f"  last={r['last']}")
    print()
    for m in sorted(set(r["mode"] for r in rows)):
        sub = [r for r in rows if r["mode"] == m]
        n = len(sub)
        def pct(k):
            return f"{sum(1 for r in sub if r[k])}/{n}"
        panic = sum(1 for r in sub if "PANIC" in r["verdict"])
        print(f"mode={m}: n={n}  W1 {pct('w1')}  W2 {pct('w2')}  W2b {pct('w2b')}  "
              f"HIT {pct('hit')}  doors {pct('doors')}  panic {panic}/{n}  "
              f"writes={sum(r['writes'] for r in sub)}  lead_uid=0: "
              f"{sum(1 for r in sub if r['lead'] == 'uid=0')}/{n}")
    bad = [r["file"] for r in rows if r["mode"] == "?"]
    if bad:
        print("\nWARNING unclassified arm in:", bad)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
