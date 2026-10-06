import glob, os, re
rows=[]
for d in sorted(glob.glob("bench-2026-10-06_*_hunt")) + sorted(glob.glob("sweep-2026-10-06_*")):
    route = "adb" if d.startswith("sweep") else "shz"
    if d.startswith("bench"):
        files = sorted(glob.glob(os.path.join(d,"attempt-*.native.log")))
    else:
        files = [f for f in sorted(glob.glob(os.path.join(d,"presteal*.log")))
                 if not f.endswith(".native.log")]
    for f in files:
        s=open(f,errors="replace").read()
        if "mcast route" not in s: continue
        pw = re.findall(r"witness\[W1: SELinux\][^\n]*page ([0-9a-f]{8,})", s)
        lk = re.findall(r"\[spray\] leaked=([0-9a-f]{8,}) slab_base=([0-9a-f]{8,})", s)
        page = int(pw[-1],16) if pw else (int(lk[-1][1],16) if lk else None)
        if page is None: continue
        st = re.search(r"memfree=(\d+) kB", s)
        rows.append(dict(run=os.path.basename(d)[:22], f=os.path.basename(f)[:20], route=route,
            page=page, w1="route won seq=1 walk#1" in s, w2="route won seq=1 walk#2" in s,
            retries=len(re.findall(r"prepare_kernel_page retry", s)),
            mem=int(st.group(1)) if st else 0,
            s14=(page>>14)&1, s15=(page>>15)&1, slot=(page>>14)&3, blk128=(page>>17)&1,
            blk256=(page>>18)&1, low=(page&0x3ffff)>>14, mig4=(page>>14)&7))
print("distinct pages:", len(set(r["page"] for r in rows)), " of", len(rows), "runs")
print(f"{'run':<23}{'file':<21}{'rt':<4}{'page':>18}  slot  W1  ret  mem")
for r in rows:
    print(f"{r['run']:<23}{r['f']:<21}{r['route']:<4}{r['page']:>18x}   {r['slot']}    {int(r['w1'])}   {r['retries']}  {r['mem']}")
print()
def tab(key, vals):
    for k in vals:
        sub=[r for r in rows if r[key]==k]
        if not sub: continue
        y=sum(1 for r in sub if r["w1"])
        print(f"  {key}={k}: n={len(sub):<3} W1 {y:>2}/{len(sub):<3} = {100*y/len(sub):3.0f}%")
for key,vals in (("slot",(0,1,2,3)),("s15",(0,1)),("s14",(0,1)),("blk128",(0,1)),("blk256",(0,1)),("mig4",tuple(range(8)))):
    print(f"--- {key}"); tab(key, vals)
for k in ("adb","shz"):
    sub=[r for r in rows if r["route"]==k]; y=sum(1 for r in sub if r["w1"])
    print(f"--- route {k}: n={len(sub)} W1 {y}/{len(sub)} = {100*y/len(sub):.0f}%")
