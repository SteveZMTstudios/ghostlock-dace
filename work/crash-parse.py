#!/usr/bin/env python3
"""crash-parse.py -- per-attempt fatal crash-site extractor for GhostLock runs.

WHY THIS EXISTS
  2026-10-06 22:0x: I classified a 6-attempt Shizuku batch by taking the FIRST
  `pc :` line in each pstore dump and concluded "5/6 died inside
  __alloc_pages_slowpath".  That was wrong.  Every pstore begins with an
  UNRELATED warning:

      WARNING: CPU: 0 PID: 1458 at mm/page_alloc.c:5255
              __alloc_pages_slowpath+0xa68/0xc1c

  and __alloc_pages_slowpath+0xa68 disassembles to `brk #0x800` -- it is the
  kernel's own WARN_ON_ONCE_GFP for a failed allocation, which this kernel
  prints as a matter of course.  The FATAL event is the LATER one:

      Unable to handle kernel read ... -> Internal error: Oops: ... [#1]

  So the rule is: take the LAST crash report, i.e. the last `pc :` line, or the
  one inside the final "Internal error:" block.  Re-parsing in order showed all
  six attempts actually died at rt_mutex_adjust_prio_chain+0x4b8 with a USER VA
  fault address -- the reclaim-miss class.

USAGE
  python crash-parse.py <dir-or-file> [more...]

Reports, per attempt: the fatal pc, the fault address, whether the address is a
user VA, and the ordered list of every crash-report marker (so the evidence is
visible, not just the verdict).

Also refuses to be fooled by a stale archive: the live /sys/fs/pstore file is
NOT read here at all -- only the archived per-attempt copy, which is the only
thing that can be attributed to that attempt.
"""
import os
import re
import sys

MARKERS = (
    "WARNING: CPU", "Unable to handle kernel", "Internal error:",
    "Kernel panic", "refcount_t:", "kernel BUG at", "Unexpected kernel BRK",
)
PC_RE = re.compile(r"\bpc : ([^\s]+)")
FAULT_RE = re.compile(r"Unable to handle kernel \w+ from unreadable memory at "
                      r"virtual address ([0-9a-f]+)")
TAG_RE = re.compile(r"^<\d>\[[^\]]*\]\[[^\]]*\]\s*")


def strip_tag(line: str) -> str:
    return TAG_RE.sub("", line).strip()


def is_user_va(addr: str) -> bool:
    """39-bit VAs on this device: user space is < 0x8000000000.

    NOTE 0 is NOT "a user VA" -- a NULL dereference is its own class and the
    distinction matters (NULL means a forged/stale field was zero, a user VA
    means the page still held an mm_struct).  Keep them apart.
    """
    if addr is None:
        return False
    if int(addr, 16) == 0:
        return False
    return int(addr, 16) < 0x8000000000


def classify(addr: str):
    if addr is None:
        return "no fault address"
    if int(addr, 16) == 0:
        return "NULL"
    return "USER VA" if int(addr, 16) < 0x8000000000 else "kernel"


def analyse(path: str) -> dict:
    with open(path, errors="replace") as fh:
        lines = fh.read().splitlines()

    markers = [(i, strip_tag(l)[:140])
               for i, l in enumerate(lines)
               if any(m in l for m in MARKERS)]
    pcs = [(i, PC_RE.search(l).group(1)) for i, l in enumerate(lines)
           if PC_RE.search(l)]
    faults = [(i, FAULT_RE.search(l).group(1)) for i, l in enumerate(lines)
              if FAULT_RE.search(l)]

    # There are two crash sites worth naming and picking one silently is how I
    # mis-classified a whole batch:
    #   * initiating  = the FIRST report's pc.  For a WARN cascade (e.g.
    #     refcount_inc on a zero refcount) this is the real cause; the later
    #     report is a consequence.
    #   * terminal    = the LAST report's pc, i.e. what the Oops printed.
    # For a plain page fault the two are the same thing.
    return {
        "path": path,
        "markers": markers,
        "init_pc": pcs[0][1] if pcs else None,
        "term_pc": pcs[-1][1] if pcs else None,
        "fault": faults[-1][1] if faults else None,
        "no_panic": not pcs,
    }


def main(argv):
    targets = []
    for a in argv:
        if os.path.isdir(a):
            for n in sorted(os.listdir(a)):
                if re.search(r"\.(ramoops|console)\.txt$", n):
                    targets.append(os.path.join(a, n))
        else:
            targets.append(a)
    if not targets:
        print("no ramoops/console archives found", file=sys.stderr)
        return 2

    rows = []
    for t in targets:
        r = analyse(t)
        name = os.path.basename(t)
        if r["no_panic"]:
            # Honest empty result: never substitute a neighbour's record.
            print(f"{name}: NO CRASH REPORT (this attempt did not panic -- "
                  f"do NOT reuse another attempt's pstore)")
            continue
        print(f"=== {name}")
        for i, m in r["markers"]:
            print(f"    L{i}: {m}")
        print(f"  -> initiating pc = {r['init_pc']}")
        if r["term_pc"] != r["init_pc"]:
            print(f"     terminal  pc = {r['term_pc']}   (cascade tail)")
        print(f"     fault = {r['fault']}  ({classify(r['fault'])})")
        rows.append((name, r["term_pc"], r["init_pc"], r["fault"]))

    if rows:
        print()
        print(f"{'attempt':<30} {'terminal pc':<42} {'initiating pc':<42} fault")
        for n, tp, ip, f in rows:
            print(f"{n:<30} {tp:<42} {ip:<42} {f} ({classify(f)})")
        from collections import Counter
        print()
        print("terminal pc histogram:")
        for pc, c in Counter(r[1] for r in rows).most_common():
            print(f"  {c:>3} x  {pc}")
        print("initiating pc histogram:")
        for pc, c in Counter(r[2] for r in rows).most_common():
            print(f"  {c:>3} x  {pc}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]) or 0)
