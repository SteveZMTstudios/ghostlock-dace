import struct, sys

ELF = r"E:/Users/Documents/Agent Workspace/security-audit/work/fw/vmlinux.elf"
data = open(ELF, "rb").read()
i = data.find(b"\x9f\xeb\x01\x00")
while i >= 0:
    hdr_len, type_off, type_len, str_off, str_len = struct.unpack_from("<5I", data, i + 4)
    if 0x10 <= hdr_len <= 0x40 and type_len > 1000:
        break
    i = data.find(b"\x9f\xeb\x01\x00", i + 1)
tb = i + hdr_len
blob = data[tb + type_off: tb + type_off + type_len]
strs = data[tb + str_off: tb + str_off + str_len]


def S(o):
    if o == 0 or o >= len(strs):
        return ""
    return strs[o:strs.find(b"\0", o)].decode("utf-8", "replace")


types = [None]
p = 0
while p < len(blob):
    no, info, sot = struct.unpack_from("<III", blob, p)
    p += 12
    vlen = info & 0xffff
    kind = (info >> 24) & 0x1f
    kflag = (info >> 31) & 1
    mem = []
    if kind in (4, 5):
        for _ in range(vlen):
            mn, mt, mo = struct.unpack_from("<III", blob, p)
            p += 12
            # kflag means mo is a bitfield: low 24 bits offset, high 8 bits size
            if kflag:
                bit_off = mo & 0xffffff
                bit_sz = mo >> 24
            else:
                bit_off = mo
                bit_sz = None
            mem.append((S(mn), mt, bit_off, bit_sz))
    elif kind == 1:
        p += 4
    elif kind == 3:
        p += 12
    elif kind in (6, 13, 15, 19):
        p += (8 if kind in (6, 13) else 12) * vlen
    elif kind in (14, 17):
        p += 4
    types.append({"name": S(no), "kind": kind, "size": sot, "mem": mem})


def tname(idx, depth=0):
    if idx == 0 or idx >= len(types):
        return "<void>"
    t = types[idx]
    if not t:
        return "<?>"
    n = t["name"]
    k = t["kind"]
    if k == 2:
        return tname(t["size"], depth + 1) + " *"
    if k in (8, 9, 10, 11, 18):
        return (n or tname(t["size"], depth + 1))
    return n or "<anon>"


def find(name, kind=None):
    out = []
    for idx, t in enumerate(types):
        if not t:
            continue
        if t["name"] == name and (kind is None or t["kind"] == kind):
            out.append(idx)
    return out


def dump(name):
    hits = find(name)
    if not hits:
        print("!! %s not found" % name)
        return
    for h in hits:
        t = types[h]
        if t["kind"] not in (4, 5):
            print("== %s id=%d kind=%d size=%d" % (name, h, t["kind"], t["size"]))
            continue
        print("== struct %s id=%d size=0x%x (%d)" % (name, h, t["size"], t["size"]))
        for mn, mt, bo, bs in t["mem"]:
            extra = " :%d" % bs if bs is not None else ""
            print("    +0x%03x  %-28s %s%s" % (bo // 8, mn, tname(mt), extra))
        print()


for want in sys.argv[1:]:
    dump(want)
