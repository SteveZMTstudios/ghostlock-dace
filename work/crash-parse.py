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
# Every kernel line carries a thread id: "<4>[ 87.750248][ T8486]" (or "[   T1]").
TID_RE = re.compile(r"\[\s*T(\d+)\]")
# The report that actually killed the device.
FATAL_RE = re.compile(r"Internal error:|Kernel panic")
# ...and the report that only warned, which on this kernel is printer noise from
# an unrelated thread (every pstore opens with one).
BENIGN_RE = re.compile(r"WARNING: CPU|refcount_t:")


def strip_tag(line: str) -> str:
    return TAG_RE.sub("", line).strip()


def tid_of(line: str):
    m = TID_RE.search(line)
    return m.group(1) if m else None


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
    pcs = [(i, tid_of(l), PC_RE.search(l).group(1))
           for i, l in enumerate(lines) if PC_RE.search(l)]
    faults = [(i, tid_of(l), FAULT_RE.search(l).group(1))
              for i, l in enumerate(lines) if FAULT_RE.search(l)]

    # ---- attribute reports to THREADS -------------------------------------
    # The first `pc :` in a dump is routinely an unrelated WARN from a different
    # thread (measured: every pstore opens with
    #   WARNING: CPU: 3 PID: 1440 at mm/page_alloc.c:5255
    #           __alloc_pages_slowpath+0xa68/0xc1c
    # and +0xa68 disassembles to brk #0x800, i.e. WARN_ON_ONCE_GFP).  Picking it
    # made me report "5/6 died inside the allocator" for a batch in which all six
    # actually died at rt_mutex_adjust_prio_chain+0x4b8.
    # So: find the thread that reported `Internal error:` / `Kernel panic` and
    # report THAT thread's pc.  Fall back to the last pc if no grouping works.
    fatal_tids = {tid_of(l) for l in lines
                  if FATAL_RE.search(l) and tid_of(l)}
    fatal_pc = fatal_first = fatal_last = fault = None
    if fatal_tids:
        mine = [pc for _, tid, pc in pcs if tid in fatal_tids]
        if mine:
            # The FIRST pc of the fatal thread is its cause, the LAST is its
            # cascade tail.  For a WARN cascade (refcount_inc on a zero
            # refcount -> brk -> spinlock blow-up) only the first is
            # informative, so keep both and never silently drop the cause.
            fatal_first, fatal_last = mine[0], mine[-1]
            fatal_pc = fatal_first
        for _, tid, f in faults:
            if tid in fatal_tids:
                fault = f
    grouped = bool(fatal_tids) and fatal_pc is not None
    if not grouped:
        fatal_pc = fatal_first = pcs[-1][2] if pcs else None
        fatal_last = pcs[-1][2] if pcs else None
        fault = faults[-1][2] if faults else None

    return {
        "path": path,
        "markers": markers,
        "fatal_pc": fatal_pc,
        "fatal_first": fatal_first,
        "fatal_last": fatal_last,
        "fault": fault,
        "grouped": grouped,
        "fatal_tids": sorted(fatal_tids),
        "all_pcs": [(tid, pc) for _, tid, pc in pcs],
        "no_panic": not pcs,
    }


def main(argv):
    targets = []
    for a in argv:
        if os.path.isdir(a):
            stems = {}
            for n in sorted(os.listdir(a)):
                m = re.match(r"(.*)\.(ramoops|console)\.txt$", n)
                if not m:
                    continue
                stem, kind = m.group(1), m.group(2)
                # prefer ramoops; keep console only if there is no ramoops
                if stem not in stems or kind == "ramoops":
                    stems[stem] = os.path.join(a, n)
            targets.extend(stems[k] for k in sorted(stems))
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
        print(f"  -> fatal pc = {r['fatal_pc']}"
              + (f"   (attributed by tid {','.join(r['fatal_tids'])})"
                 if r["grouped"] else "   (ungrouped: took the LAST pc)"))
        if r["fatal_last"] != r["fatal_first"]:
            print(f"     cascade tail = {r['fatal_last']}")
        print(f"     fault = {r['fault']}  ({classify(r['fault'])})")
        if len(r["all_pcs"]) > 1:
            print(f"     all pc : lines = "
                  + "; ".join(f"T{tid}:{pc}" for tid, pc in r["all_pcs"]))
        rows.append((name, r["fatal_pc"], r["fault"]))

    if rows:
        print()
        print(f"{'attempt':<30} {'fatal pc':<42} fault")
        for n, pc, f in rows:
            print(f"{n:<30} {str(pc):<42} {f} ({classify(f)})")
        from collections import Counter
        print()
        print("fatal pc histogram:")
        for pc, c in Counter(r[1] for r in rows).most_common():
            print(f"  {c:>3} x  {pc}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]) or 0)
