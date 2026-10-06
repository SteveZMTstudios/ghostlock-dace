import glob, os, re, sys
rows=[]
for d in sorted(glob.glob("bench-2026-10-06_*_hunt")) + sorted(glob.glob("sweep-2026-10-06_*")):
    files = sorted(glob.glob(os.path.join(d,"attempt-*.native.log"))) or \
            sorted(glob.glob(os.path.join(d,"presteal*.log")))
    files = [f for f in files if not f.endswith(".native.log") or "bench" in f]
    for f in files:
        try: s=open(f,errors="replace").read()
        except Exception: continue
        if len(s) < 500: continue
        retries = len(re.findall(r"prepare_kernel_page retry", s))
        ok = re.findall(r"prepare_kernel_page ok attempt=(\d+)", s)
        w1 = len(re.findall(r"route won seq=1 walk#1", s))>0
        w2 = len(re.findall(r"route won seq=1 walk#2", s))>0
        writes = len(re.findall(r"write LANDED", s))
        m0 = re.search(r"\[churn\] \d+ vmstat-pages/s memfree=(\d+)", s)
        st = re.search(r"memfree=(\d+) kB", s)
        churns = re.findall(r"\[churn\][^\n]*memfree=(\d+) kB", s)
        rows.append(dict(run=os.path.basename(d)[:24], f=os.path.basename(f),
                         retries=retries, acc=(ok[-1] if ok else "-"),
                         w1=w1, w2=w2, w=writes,
                         m_start=(st.group(1) if st else "?"),
                         m_first=(churns[0] if churns else "?"),
                         m_last=(churns[-1] if churns else "?")))
print(f"{'run':<25}{'file':<22}{'retry':>5}{'acc':>4}{'W1':>4}{'W2':>4}{'w':>3}  {'memstate':>9}{'mem1st':>9}{'memlast':>9}")
for r in rows:
    print(f"{r['run']:<25}{r['f']:<22}{r['retries']:>5}{r['acc']:>4}{int(r['w1']):>4}{int(r['w2']):>4}{r['w']:>3}  {r['m_start']:>9}{r['m_first']:>9}{r['m_last']:>9}")
yes=[r['retries'] for r in rows if r['w1']]; no=[r['retries'] for r in rows if not r['w1']]
print(f"\nW1 landed n={len(yes)}  retries: {sorted(yes)}")
print(f"W1 missed n={len(no)}  retries: {sorted(no)}")
if yes and no:
    print(f"mean retries  W1=y {sum(yes)/len(yes):.2f}   W1=n {sum(no)/len(no):.2f}")
