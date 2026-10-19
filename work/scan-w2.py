#!/usr/bin/env python3
# Correlate the W2 real_cred (fresh page) witness with the second-shot outcome,
# across every archived run, to test "chead=1 (HIT) => routed=0".
import os, re, glob
ROOT = os.path.dirname(os.path.abspath(__file__))
rows = []
for d in glob.glob(os.path.join(ROOT, "appshot-*")) + [os.path.join(ROOT, "EVIDENCE-2026-10-12-2358", n) for n in os.listdir(os.path.join(ROOT, "EVIDENCE-2026-10-12-2358")) if n.startswith("native-")]:
    p = os.path.join(d, "native.log") if os.path.isdir(d) else d
    if not os.path.isfile(p):
        continue
    t = open(p, "r", errors="replace").read()
    m = re.findall(r"witness\[W2: real_cred \(fresh page\)\]: page=\S+ pfn=\S+ flags=\S+ slab=\S+ buddy=(\S+) chead=(\S+) -> (\S+)", t)
    if not m:
        continue
    buddy, chead, verdict = m[-1]
    r = re.findall(r"second shot \(fresh page\) routed=(\d)", t)
    rows.append((chead, buddy, verdict, r[-1] if r else "-", os.path.basename(p)))
from collections import Counter
c = Counter((chead, verdict, routed) for chead, buddy, verdict, routed, _ in rows)
print("chead | verdict        | routed | n")
for (chead, verdict, routed), n in sorted(c.items()):
    print(f"{chead:>5} | {verdict:<14} | {routed:<6} | {n}")
print()
print("detail:")
for chead, buddy, verdict, routed, name in sorted(rows):
    print(f"  chead={chead} buddy={buddy} {verdict:<12} routed={routed}  {name}")
