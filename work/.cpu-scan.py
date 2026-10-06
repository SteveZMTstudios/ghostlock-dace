import glob, os, re
rows=[]
for d in sorted(glob.glob("bench-2026-10-06_*_hunt")) + sorted(glob.glob("sweep-2026-10-06_*")):
    route = "adb" if d.startswith("sweep") else "shz"
    files = (sorted(glob.glob(os.path.join(d,"attempt-*.native.log"))) if d.startswith("bench")
             else [f for f in sorted(glob.glob(os.path.join(d,"presteal*.log"))) if not f.endswith(".native.log")])
    for f in files:
        s=open(f,errors="replace").read()
        if "mcast route enter" not in s: continue
        pr=re.search(r"cpu pair: main=(\d+) consumer=(\d+)", s)
        ct=re.search(r"consumer thread tid=\d+ cpu=(\d+) \(target=(\d+)\)", s)
        remap=len(re.findall(r"not active; remapping", s))
        warn_cpu=len(re.findall(r"only \d+ active CPU", s))
        rows.append(dict(run=os.path.basename(d)[:22], f=os.path.basename(f)[:20], route=route,
                         main=int(pr.group(1)) if pr else -1, cons=int(pr.group(2)) if pr else -1,
                         ct_cpu=int(ct.group(1)) if ct else -1, ct_tgt=int(ct.group(2)) if ct else -1,
                         remap=remap, warn_cpu=warn_cpu,
                         w1="route won seq=1 walk#1" in s))
print(f"n={len(rows)}  W1={sum(1 for r in rows if r['w1'])}")
def tab(key,vals=None):
    vs = vals if vals else sorted(set(r[key] for r in rows))
    for k in vs:
        sub=[r for r in rows if r[key]==k]
        if not sub: continue
        y=sum(1 for r in sub if r["w1"])
        print(f"  {key}={k}: n={len(sub):<3} W1 {y:>2}/{len(sub):<3} = {100*y/len(sub):3.0f}%")
for k in ("main","cons","ct_cpu","ct_tgt","remap","warn_cpu"): print(f"--- {k}"); tab(k)
print("--- main+cons 组合")
for k in sorted(set((r["main"],r["cons"]) for r in rows)):
    sub=[r for r in rows if (r["main"],r["cons"])==k]
    y=sum(1 for r in sub if r["w1"])
    print(f"  ({k[0]},{k[1]}): n={len(sub):<3} W1 {y:>2}/{len(sub):<3} = {100*y/len(sub):3.0f}%")
