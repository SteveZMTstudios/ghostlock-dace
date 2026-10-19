import glob, re, io, os
rows=[]
for f in sorted(glob.glob("ovr-*.log")+glob.glob("streak-*arc/shot*-native.log")
                +glob.glob("EVIDENCE-*/native-*.log")):
    try: s=io.open(f,encoding="utf-8",errors="replace").read()
    except: continue
    # 最后一个 fresh-page 见证
    wit=re.findall(r"witness\[W2: real_cred \(fresh page\)\]: page=(\w+) pfn=\w+ flags=(\w+) slab=(\d) buddy=(\d) chead=(\d) -> (\w+)", s)
    routed=re.findall(r"second shot \(fresh page\) routed=(\d)", s)
    orac=re.findall(r"ORACLE child exit: exited=\d+ code=(\d+)", s)
    rows.append((os.path.basename(f), wit[-1] if wit else None, routed[-1] if routed else None,
                 orac[-1] if orac else None))
print("%-34s %-46s %-6s %s" % ("run","last fresh-page witness","routed","oracle_code"))
for n,w,r,o in rows:
    if w is None:
        print("%-34s %-46s %-6s %s" % (n,"(no fresh-page witness)",r or "-",o or "-")); continue
    print("%-34s %-46s %-6s %s" % (n,"flags=%s slab=%s buddy=%s chead=%s ->%s"%(w[1],w[2],w[3],w[4],w[5]), r or "-", o or "-"))
# 汇总
from collections import Counter
c=Counter()
for n,w,r,o in rows:
    if w is None or r is None: continue
    c[(("buddy=%s"%w[3]),("chead=%s"%w[4]),("routed=%s"%r))]+=1
print("\n=== 汇总 (buddy, chead) -> routed ===")
for k,v in sorted(c.items()): print(k,v)
