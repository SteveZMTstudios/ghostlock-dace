import glob, os, re
rows=[]
def g(s,pat,cast=int,dflt=None):
    m=re.search(pat,s)
    if not m: return dflt
    try: return cast(m.group(1))
    except Exception: return dflt
for d in sorted(glob.glob("bench-2026-10-06_*_hunt")) + sorted(glob.glob("sweep-2026-10-06_*")):
    route = "adb" if d.startswith("sweep") else "shz"
    files = (sorted(glob.glob(os.path.join(d,"attempt-*.native.log"))) if d.startswith("bench")
             else [f for f in sorted(glob.glob(os.path.join(d,"presteal*.log"))) if not f.endswith(".native.log")])
    for f in files:
        s=open(f,errors="replace").read()
        if "mcast route enter" not in s: continue
        fire=re.search(r"\[settle\] firing: \S+?=(\d+) .*after (\d+)ms", s)
        rows.append(dict(
            run=os.path.basename(d)[:22], f=os.path.basename(f)[:20], route=route,
            boot_ms=g(s,r"startup context[^\n]*boot_ms=(\d+)"),
            procs=g(s,r"state[^\n]*procs=(\d+)"),
            memavail=g(s,r"state[^\n]*memavail=(\d+)"),
            zone_free=g(s,r"state[^\n]*zone_free=(\d+)"),
            pcp_sum=g(s,r"state[^\n]*pcp_sum=(\d+)"),
            pcp_max=g(s,r"state[^\n]*pcp_max=(\d+)"),
            mm_num=g(s,r"state[^\n]*mm_struct=(\d+)/"),
            mm_slabs=g(s,r"state[^\n]*mm_struct=\d+/(\d+)/"),
            alps=g(s,r"state[^\n]*alloc_pages_per_s=(\d+)"),
            settle_val=int(fire.group(1)) if fire else None,
            settle_at=int(fire.group(2)) if fire else None,
            retries=len(re.findall(r"prepare_kernel_page retry", s)),
            leak_t=float(re.search(r"futex collisions found \+(\d+)ms",s).group(1))/1000 if re.search(r"futex collisions found \+(\d+)ms",s) else None,
            w1="route won seq=1 walk#1" in s))
print("n =", len(rows), " W1 =", sum(1 for r in rows if r["w1"]))
keys=["boot_ms","procs","memavail","zone_free","pcp_sum","pcp_max","mm_num","mm_slabs","alps","settle_val","settle_at","retries","leak_t"]
print(f"{'feature':<12}{'W1=y n':>8}{'mean':>13}{'W1=n n':>8}{'mean':>13}{'delta%':>9}")
for k in keys:
    A=[r[k] for r in rows if r["w1"] and r[k] is not None]
    B=[r[k] for r in rows if not r["w1"] and r[k] is not None]
    if not A or not B: continue
    ma=sum(A)/len(A); mb=sum(B)/len(B)
    d=100*(ma-mb)/mb if mb else 0
    print(f"{k:<12}{len(A):>8}{ma:>13.1f}{len(B):>8}{mb:>13.1f}{d:>8.0f}%")
print()
# strongest candidate: boot_ms — show distribution
ys=sorted(r["boot_ms"] for r in rows if r["w1"] and r["boot_ms"])
ns=sorted(r["boot_ms"] for r in rows if not r["w1"] and r["boot_ms"])
print("W1=yes boot_ms:", ys[:5],"...",ys[-5:])
print("W1=no  boot_ms:", ns[:5],"...",ns[-5:])
for lo,hi in ((0,120000),(120000,300000),(300000,600000),(600000,1200000),(1200000,10**9)):
    a=[r for r in rows if r["boot_ms"] and lo<=r["boot_ms"]<hi]
    if not a: continue
    y=sum(1 for r in a if r["w1"])
    print(f"  boot_ms {lo//1000}-{hi//1000}s: n={len(a):<3} W1 {y}/{len(a)} = {100*y/len(a):3.0f}%")

print("\n=== settle_val 阈值切分（仅 vmstat 判据） ===")
vm=[r for r in rows if r["settle_val"] is not None and r["settle_at"] is not None]
for thr in (80,200,400,800,1600):
    a=[r for r in vm if r["settle_val"]<=thr]; b=[r for r in vm if r["settle_val"]>thr]
    def pc(x): return f"{sum(1 for r in x if r['w1'])}/{len(x)}" if x else "-"
    print(f"  val<={thr:<5} W1 {pc(a):>8}    val>{thr:<5} W1 {pc(b):>8}")
print("\n=== 按 settle_at ===")
for at in (15000,20000):
    a=[r for r in vm if r["settle_at"]==at]
    print(f"  at={at}: n={len(a):<3} W1 {sum(1 for r in a if r['w1'])}/{len(a)} = {100*sum(1 for r in a if r['w1'])/max(1,len(a)):.0f}%")
print("\n=== 同批次内（attempt 序位）===")
