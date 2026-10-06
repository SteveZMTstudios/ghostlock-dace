import struct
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
off = 0
while off < len(blob) - 11:
    name_off, info, size = struct.unpack_from("<III", blob, off)
    kind = (info >> 24) & 0x1f
    vlen = info & 0xffff
    off += 12
    members = []
    if kind in (4, 5):
        for _ in range(vlen):
            m_off, m_type, m_bits = struct.unpack_from("<III", blob, off)
            off += 12
            members.append((S(m_off), m_type, m_bits if (m_bits >> 24) else (m_bits & 0xffffff)))
    elif kind == 1:
        off += 4
    elif kind == 3:
        off += 12
    elif kind == 6:
        off += vlen * 8
    elif kind == 13:
        off += vlen * 8
    elif kind == 14:
        off += 4
    elif kind == 15:
        off += vlen * 12
    elif kind == 17:
        off += 4
    elif kind == 19:
        off += vlen * 12
    types.append({"name": S(name_off), "kind": kind, "size": size, "members": members})


def show(nm):
    for t in types[1:]:
        if t and t["name"] == nm and t["kind"] == 4 and t["size"] > 0:
            print("=== %s size=0x%x" % (nm, t["size"]))
            for m, ty, b in t["members"]:
                print("   %-22s off=0x%x" % (m, b // 8))
            return
    print("!! %s not found" % nm)


show("rt_mutex_base")
show("rt_mutex_waiter")
show("rb_root_cached")
for t in types[1:]:
    if t and t["name"] == "task_struct" and t["kind"] == 4 and t["size"] > 5000:
        print("=== task_struct size=0x%x" % t["size"])
        for m, ty, b in t["members"]:
            if m in ("pi_blocked_on", "pi_waiters", "pi_top_task", "prio", "normal_prio",
                     "rt_priority", "stack", "on_cpu", "curr_chain_key"):
                print("   %-22s off=0x%x" % (m, b // 8))
        break
