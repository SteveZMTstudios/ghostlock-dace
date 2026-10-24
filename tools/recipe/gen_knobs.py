#!/usr/bin/env python3
"""Generate the runtime-knob registry for the dace payload.

Why this exists (round112): the payload reads 60 GHOSTLOCK_* environment
variables, but `--help` documented 2 and docs/ documented none, so the whole
tuning surface was tribal knowledge that had to be re-archaeologised from the C
source every session.  This script derives the list *from the source* so the
registry cannot drift away from the code.

Outputs:
  work/recipe/knobs.tsv    name<TAB>file<TAB>line<TAB>guessed-default<TAB>context
  (the C table for --env-dump is emitted too, ready to paste)

Usage: python gen_knobs.py [srcdir]
"""
import os
import re
import sys
import glob

SRC = sys.argv[1] if len(sys.argv) > 1 else "src/core"
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "knobs.tsv")

GETENV = re.compile(r'getenv\(\s*"(GHOSTLOCK_[A-Z0-9_]+)"\s*\)')

# A default is "guessed" when the 10 lines after the getenv() mention a numeric
# or string literal that is then used; this is deliberately conservative -- the
# point is to give a human a starting point, never to be authoritative.
def guess_default(lines, idx):
    window = lines[idx:idx + 10]
    for ln in window:
        m = re.search(r'(?:int|long|unsigned)?\s*\w+\s*=\s*(-?0x[0-9a-fA-F]+|-?\d+)\s*;', ln)
        if m:
            return m.group(1)
    for ln in window:
        m = re.search(r'strcmp\(\s*\w+\s*,\s*"([^"]+)"\s*\)', ln)
        if m:
            return '"%s"' % m.group(1)
    return ""


def main():
    rows = []
    for path in sorted(glob.glob(os.path.join(SRC, "*.c"))):
        with open(path, encoding="utf-8", errors="replace") as fh:
            lines = fh.read().splitlines()
        for i, line in enumerate(lines):
            for m in GETENV.finditer(line):
                name = m.group(1)
                ctx = lines[i].strip()[:150]
                rows.append((name, os.path.basename(path), str(i + 1),
                             guess_default(lines, i), ctx))
    rows.sort(key=lambda r: r[0])
    with open(OUT, "w", encoding="utf-8") as fh:
        fh.write("knob\tsource\tline\tdefault?\tcontext\n")
        for r in rows:
            fh.write("\t".join(r) + "\n")

    names = sorted({r[0] for r in rows})
    print("distinct runtime knobs: %d  (getenv sites: %d)" % (len(names), len(rows)))
    for r in rows:
        print("%-30s %-10s:%-5s %-8s %s" % (r[0], r[1], r[2], r[3], r[4][:70]))

    print("\n--- C table for --env-dump (paste into main.c) ---")
    for n in names:
        print('  "%s",' % n)

    return 0


if __name__ == "__main__":
    sys.exit(main())
