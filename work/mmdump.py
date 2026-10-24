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
    e = strs.find(b"\0", o)
    return strs[o:e].decode("utf-8", "replace")

types = [None]
p = 0
while p < len(blob):
    name_off, info, size = struct.unpack_from("<III", blob, p)
    vlen = info & 0xffff
    kind = (info >> 24) & 0x1f
    kflag = (info >> 31) & 1
    p += 12
    extra = b""
    if kind in (4, 5):  # STRUCT/UNION
        extra = blob[p:p + 12 * vlen]; p += 12 * vlen
    elif kind == 1:  # INT
        extra = blob[p:p + 4]; p += 4
    elif kind == 3:  # ARRAY
        extra = blob[p:p + 12]; p += 12
    elif kind == 6:  # ENUM
        extra = blob[p:p + 8 * vlen]; p += 8 * vlen
    elif kind == 13:  # FUNC_PROTO
        extra = blob[p:p + 8 * vlen]; p += 8 * vlen
    elif kind == 14:  # VAR
        extra = blob[p:p + 4]; p += 4
    elif kind == 15:  # DATASEC
        extra = blob[p:p + 12 * vlen]; p += 12 * vlen
    elif kind == 17:  # DECL_TAG
        extra = blob[p:p + 8]; p += 8
    elif kind == 19:  # ENUM64
        extra = blob[p:p + 12 * vlen]; p += 12 * vlen
    types.append((S(name_off), kind, size, kflag, extra))
print("types=%d (BTF at 0x%x)" % (len(types) - 1, i))

def show(struct_name, lo=None, hi=None):
    for idx, t in enumerate(types):
        if t is None:
            continue
        name, kind, size, kflag, extra = t
        if kind != 4 or name != struct_name:
            continue
        print("\n=== %s size=0x%x (%d) ===" % (name, size, size))
        out = []
        flatten(idx, 0, out)
        out.sort()
        for byte_off, mname, ty in out:
            if lo is not None and not (lo <= byte_off <= hi):
                continue
            tn = ("%s %s" % (["?", "int", "ptr", "array", "struct", "union", "enum", "fwd", "typedef",
                              "volatile", "const", "restrict", "func", "proto", "var", "datasec",
                              "float", "decl_tag", "type_tag", "enum64"][ty[1]] if ty and ty[1] < 20 else "?",
                              ty[0] if ty else "?"))
            print("  +0x%-4x %-32s %s" % (byte_off, mname, tn))
        return
    print("%s NOT FOUND" % struct_name)


def flatten(idx, base, out, depth=0):
    """Expand anonymous struct/union members (mm_struct wraps everything in one)."""
    name, kind, size, kflag, extra = types[idx]
    if depth > 6 or kind != 4:
        return
    for m in range(len(extra) // 12):
        mname_off, mtype, moff = struct.unpack_from("<III", extra, m * 12)
        bit = (moff >> 24) if kflag else 0
        byte_off = base + ((moff & 0xffffff) // 8 if kflag else moff // 8)
        mname = S(mname_off)
        ty = types[mtype] if mtype < len(types) else None
        if ty and ty[1] in (4, 5) and not mname:
            flatten(mtype, byte_off, out, depth + 1)
        else:
            out.append((byte_off, mname or ("<anon+0x%x>" % byte_off), ty))

show("mm_struct", 0x300, 0x380)
show("core_state")
show("rt_mutex_base")
show("rt_mutex")
