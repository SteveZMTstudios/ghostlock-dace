#!/usr/bin/env python3
"""Dump /memory and /reserved-memory (base,size) from every FDT inside an image."""
import struct, sys

FDT_MAGIC = b"\xd0\x0d\xfe\xed"


def be32(d, o):
    return struct.unpack_from(">I", d, o)[0]


def parse(d, p, path="/", out=None):
    if out is None:
        out = []
    total = be32(d, p + 4)
    so = be32(d, p + 8)
    stringsoff = be32(d, p + 12)
    strsz = be32(d, p + 32)
    structsz = be32(d, p + 36)
    ss = p + so
    se = ss + structsz
    strs = p + stringsoff
    q = ss
    stack = []
    ac = 2
    sc = 1
    node_ac = {}   # path -> (ac, sc)
    while q + 4 <= se:
        tok = be32(d, q)
        if tok == 1:
            nul = d.find(b"\0", q + 4, se)
            name = d[q + 4:nul].decode("utf8", "replace")
            nm = name.split("@")[0]
            cur = (stack[-1] if stack else ("", ac, sc))
            stack.append((nm, cur[1], cur[2]))
            q = (nul + 1 + 3) // 4 * 4
        elif tok == 2:
            if stack:
                stack.pop()
            q += 4
        elif tok == 3:
            sz = be32(d, q + 4)
            no = be32(d, q + 8)
            e = d.find(b"\0", strs + no, p + stringsoff + strsz)
            pn = d[strs + no:e].decode("utf8", "replace")
            val = d[q + 12:q + 12 + sz]
            if stack:
                stack[-1] = (stack[-1][0], stack[-1][1], stack[-1][2])
                pathstr = "/" + "/".join(s[0] for s in stack if s[0])
                if pn == "#address-cells" and sz == 4:
                    stack[-1] = (stack[-1][0], be32(val, 0), stack[-1][2])
                elif pn == "#size-cells" and sz == 4:
                    stack[-1] = (stack[-1][0], stack[-1][1], be32(val, 0))
                elif pn == "reg" and stack[-1][1] in (1, 2) and stack[-1][2] in (1, 2):
                    a, s = stack[-1][1], stack[-1][2]
                    if len(val) < (a + s) * 4 or (a + s) * 4 > len(val):
                        pass
                    else:
                        base = be32(val, 0) if a == 1 else struct.unpack_from(">Q", val, 0)[0]
                        size = be32(val, a * 4) if s == 1 else struct.unpack_from(">Q", val, a * 4)[0]
                        out.append((pathstr, base, size, pn))
                elif pn in ("MemLabel", "mem-label", "model", "compatible", "label"):
                    try:
                        txt = val.rstrip(b"\0").decode("utf8")
                    except Exception:
                        txt = val.hex()
                    out.append((pathstr, None, None, pn + "=" + txt))
            q = (q + 12 + sz + 3) // 4 * 4
        elif tok == 4:
            q += 4
        elif tok == 9:
            break
        else:
            break
    return out


def scan(path):
    d = open(path, "rb").read()
    cur = 0
    idx = 0
    while True:
        p = d.find(FDT_MAGIC, cur)
        if p < 0:
            break
        cur = p + 4
        try:
            total = be32(d, p + 4)
            ver = be32(d, p + 20)
        except Exception:
            continue
        if total < 40 or p + total > len(d) or ver < 16 or ver > 17:
            continue
        idx += 1
        rows = parse(d, p)
        interesting = [r for r in rows if r[0].count("/") <= 2 or "/reserved-memory/" in r[0] or "memory" in r[0]]
        if not interesting:
            continue
        print("### FDT #%d @0x%x ver=%d total=%d" % (idx, p, ver, total))
        for (pathstr, base, size, extra) in rows:
            if ("/reserved-memory/" in pathstr and pathstr.count("/") == 2) or pathstr == "/memory" or pathstr in ("", "/"):
                if base is not None:
                    print("   %-42s base=%#012x size=%#012x (%d MB)" % (pathstr, base, size, size >> 20))
                else:
                    print("   %-42s %s" % (pathstr, extra))
        print()


for f in sys.argv[1:]:
    print("=========", f)
    scan(f)
