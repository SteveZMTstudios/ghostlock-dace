import re, sys, os
def norm(p):
    out=[]
    for l in open(p,errors="replace"):
        l=l.rstrip("\n")
        if not l.strip(): continue
        l=re.sub(r"\b[0-9a-f]{8,}\b","A",l)
        l=re.sub(r"\d+\.\d+","N",l)
        l=re.sub(r"\b\d+\b","N",l)
        l=re.sub(r"N{2,}(?:ms|s|%)","N",l)
        out.append(l)
    return out
a=sys.argv[1]; b=sys.argv[2]
A,B=norm(a),norm(b)
import difflib
print(f"### {os.path.basename(os.path.dirname(a))}/{os.path.basename(a)}  vs  {os.path.basename(os.path.dirname(b))}/{os.path.basename(b)}")
d=list(difflib.unified_diff(A,B,"OK","FAIL",lineterm="",n=1))
print("\n".join(d[:150]))
print(f"\n[lines OK={len(A)} FAIL={len(B)}]")
