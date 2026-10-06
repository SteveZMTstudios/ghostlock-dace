import glob, os, re
rows=[]
for d in sorted(glob.glob("bench-2026-10-06_*_hunt")) + sorted(glob.glob("sweep-2026-10-06_*")):
    route = "adb" if d.startswith("sweep") else "shz"
    files = (sorted(glob.glob(os.path.join(d,"attempt-*.native.log"))) if d.startswith("bench")
             else [f for f in sorted(glob.glob(os.path.join(d,"presteal*.log"))) if not f.endswith(".native.log")])
    for f in files:
        s=open(f,errors="replace").read()
        if "mcast route" not in s and "[settle]" not in s: continue
        m=re.search(r"\[settle\] churn metric = (\S+)", s)
        fire=re.search(r"\[settle\] firing: (\S+?)=(\d+) \(calm<=(\d+)\) after (\d+)ms", s)
        rows.append(dict(run=os.path.basename(d)[:22], f=os.path.basename(f)[:20], route=route,
                         metric=m.group(1) if m else "?",
                         fired=fire.group(4) if fire else "-",
                         val=fire.group(2) if fire else "-",
                         calm=fire.group(3) if fire else "-",
                         w1="route won seq=1 walk#1" in s, w2="route won seq=1 walk#2" in s))
print(f"{'run':<23}{'file':<21}{'rt':<4}{'metric':<20}{'fire':>6}{'val':>7}{'calm':>6}  W1 W2")
for r in rows: print(f"{r['run']:<23}{r['f']:<21}{r['route']:<4}{r['metric']:<20}{r['fired']:>6}{r['val']:>7}{r['calm']:>6}   {int(r['w1'])}  {int(r['w2'])}")
print()
for met in sorted(set(r["metric"] for r in rows)):
    sub=[r for r in rows if r["metric"]==met]
    y=sum(1 for r in sub if r["w1"]); y2=sum(1 for r in sub if r["w2"])
    print(f"metric={met:<22} n={len(sub):<3} W1 {y:>2}/{len(sub):<3} ={100*y/len(sub):4.0f}%   W2 {y2:>2}/{len(sub):<3} ={100*y2/len(sub):4.0f}%")
print()
for rt in ("adb","shz"):
    sub=[r for r in rows if r["route"]==rt]
    mm={}
    for r in sub: mm[r["metric"]]=mm.get(r["metric"],0)+1
    print(f"route {rt}: n={len(sub)}  metrics={mm}")
