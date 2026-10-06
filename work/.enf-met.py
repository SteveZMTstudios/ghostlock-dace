import glob, os, re
rows=[]
for d in sorted(glob.glob("bench-2026-10-06_*_hunt")) + sorted(glob.glob("sweep-2026-10-06_*")):
    route = "adb" if d.startswith("sweep") else "shz"
    files = (sorted(glob.glob(os.path.join(d,"attempt-*.native.log"))) if d.startswith("bench")
             else [f for f in sorted(glob.glob(os.path.join(d,"presteal*.log"))) if not f.endswith(".native.log")])
    for f in files:
        s=open(f,errors="replace").read()
        if "[settle]" not in s: continue
        enf=re.search(r"startup context[^\n]*enforce=(\d)", s)
        bi=re.search(r"launch[^\n]*boot_id=([0-9a-f]{8})", s)
        m=re.search(r"\[settle\] churn metric = (\S+)", s)
        fire=re.search(r"\[settle\] firing: \S+?=(\d+) \(calm<=(\d+)\) after (\d+)ms", s)
        rows.append(dict(run=os.path.basename(d)[:22], f=os.path.basename(f)[:20], route=route,
            enf=enf.group(1) if enf else "?", metric=(m.group(1) if m else "?"),
            val=fire.group(1) if fire else "-", calm=fire.group(2) if fire else "-",
            at=fire.group(3) if fire else "-",
            w1="route won seq=1 walk#1" in s))
print(f"{'run':<23}{'f':<21}{'rt':<4}{'enf':<4}{'metric':<20}{'at':>6}{'val':>7}{'calm':>6}  W1")
for r in rows: print(f"{r['run']:<23}{r['f']:<21}{r['route']:<4}{r['enf']:<4}{r['metric']:<20}{r['at']:>6}{r['val']:>7}{r['calm']:>6}   {int(r['w1'])}")
print()
for k in ("0","1"):
    sub=[r for r in rows if r["enf"]==k]
    if not sub: continue
    y=sum(1 for r in sub if r["w1"])
    mm={}
    for r in sub: mm[r["metric"]]=mm.get(r["metric"],0)+1
    print(f"enforce={k}: n={len(sub):<3} W1 {y}/{len(sub)} = {100*y/len(sub):3.0f}%  metrics={mm}")
