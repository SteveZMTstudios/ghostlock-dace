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
import subprocess
import sys


def class_of(dirpath, attempt):
    """Fatal pc for THIS attempt, attributed by thread (crash-parse.py).

    The batch CSV's panicsite takes the FIRST 'pc :' in the dump, and every dump
    opens with the unrelated 'WARNING ... __alloc_pages_slowpath+0xa68' -- so it
    is not usable as a class.  And an archived ramoops cannot even say whether the
    attempt panicked at all, because /sys/fs/pstore keeps the most recent record.
    panic-vs-not comes from the batch CSV verdict; the CLASS comes from here.
    """
    rp = os.path.join(dirpath, f"presteal40-a{attempt}.ramoops.txt")
    if not os.path.exists(rp):
        return "-"
    try:
        out = subprocess.run([sys.executable, os.path.join(os.path.dirname(
            os.path.abspath(__file__)), "crash-parse.py"), rp],
            capture_output=True, text=True, timeout=90).stdout
    except Exception:
        return "?"
    m = re.search(r"fatal pc = (\S+)", out)
    if not m:
        return "-"
    f = re.search(r"fault = (\S+)", out)
    return m.group(1) + ("|" + f.group(1) if f else "")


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
    fire = re.search(r"\[settle\] firing: (\S+?)=(\d+) \(calm<=(\d+)\) after (\d+)ms", s)
    metric = re.search(r"\[settle\] churn metric = (\S+)", s)
    enf = re.search(r"startup context[^\n]*enforce=(\d)", s)
    stages = re.findall(r"=== ([A-Za-z0-9:_ .+-]+) ===", s)
    return dict(
        file=os.path.basename(path), dir=os.path.basename(os.path.dirname(path)),
        mode=mode,
        enf=(enf.group(1) if enf else "?"),
        # The churn metric is chosen at runtime ('first readable source wins'), and
        # /proc/pressure/memory is SELinux-denied to the shell domain while
        # enforcing -- so the metric is a 1:1 proxy for the SELinux mode at start.
        # It MUST be carried into the analysis: an arm that happens to start
        # permissive gets the better gate and is therefore advantaged on W1.
        cm=("psi" if metric and "psi" in metric.group(1) else
            ("vmstat" if metric else "?")),
        pool=(f"h{pool.group(1)}/s{pool.group(2)}/r{pool.group(3)}" if pool else "-"),
        settle=(f"{fire.group(2)}@{fire.group(4)}" if fire else "-"),
        w1="route won seq=1 walk#1" in s,
        w2="route won seq=1 walk#2" in s,
        w2b="route won seq=1 walk#3" in s,
        repair="W2b repair routed=1" in s,
        hit="-> HIT" in s,
        doors="[GLROOT] payload: doors open" in s,
        complete="exploit complete" in s,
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
        idx = int(m.group(1)) if m else -1
        r["verdict"], r["panicsite"] = vmap.get((r["dir"], idx), ("?", "-"))
        r["cls"] = class_of(r["dir"], idx) if "PANIC" in r["verdict"] else "-"
        rows.append(r)
    if not rows:
        print("no attempts found in", argv)
        return 1
    print(f"{'dir':<26}{'file':<20}{'md':<3}{'enf':<4}{'cm':<8}{'pool':<14}"
          f"{'settle':<12}{'W1':>3}{'W2':>3}{'W3':>3}{'rep':>4}{'HIT':>4}{'cmp':>4}"
          f"{'w':>3}  verdict / pc")
    for r in rows:
        print(f"{r['dir']:<26}{r['file']:<20}{r['mode']:<3}{r['enf']:<4}{r['cm']:<8}"
              f"{r['pool']:<14}{r['settle']:<12}{int(r['w1']):>3}{int(r['w2']):>3}"
              f"{int(r['w2b']):>3}{int(r['repair']):>4}{int(r['hit']):>4}"
              f"{int(r['complete']):>4}{r['writes']:>3}  {r['verdict']:<22}"
              f"{r['cls'][:50]:<52} last={r['last']}")
    print()
    for m in sorted(set(r["mode"] for r in rows)):
        sub = [r for r in rows if r["mode"] == m]
        n = len(sub)
        def pct(k):
            return f"{sum(1 for r in sub if r[k])}/{n}"
        panic = sum(1 for r in sub if "PANIC" in r["verdict"])
        print(f"mode={m}: n={n}  W1 {pct('w1')}  W2 {pct('w2')}  W3 {pct('w2b')}  "
              f"repair_ok {pct('repair')}  HIT {pct('hit')}  complete {pct('complete')}  "
              f"panic {panic}/{n}  lead_uid=0 {sum(1 for r in sub if r['lead'] == 'uid=0')}/{n}")
    print()
    print("FATAL CLASS PER ARM (reclaim miss = +0x4b8 with a USER VA; "
          "+0x1b0/+0xe88 = the forged object did not survive the walk):")
    for m in sorted(set(r["mode"] for r in rows)):
        sub = [r for r in rows if r["mode"] == m and "PANIC" in r["verdict"]]
        h = {}
        for r in sub:
            k = r["cls"].split("|")[0]
            k = ("+0x4b8" if "0x4b8" in k else "+0x1b0" if "0x1b0" in k else
                 "+0xe88" if "0xe88" in k else ("none" if k in ("-", "?") else k))
            h[k] = h.get(k, 0) + 1
        print(f"  mode={m}: " + "  ".join(f"{k}={v}" for k, v in sorted(h.items())))
    print()
    print("STRATIFIED BY CHURN METRIC (== SELinux mode at start; do not pool these):")
    for cm in sorted(set(r["cm"] for r in rows)):
        for m in sorted(set(r["mode"] for r in rows)):
            sub = [r for r in rows if r["cm"] == cm and r["mode"] == m]
            if not sub:
                continue
            n = len(sub)
            print(f"  cm={cm:<7} mode={m}: n={n}  W1 {sum(1 for r in sub if r['w1'])}/{n}  "
                  f"W2 {sum(1 for r in sub if r['w2'])}/{n}  "
                  f"complete {sum(1 for r in sub if r['complete'])}/{n}")
    bad = [r["file"] for r in rows if r["mode"] == "?"]
    if bad:
        print("\nWARNING unclassified arm in:", bad)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
