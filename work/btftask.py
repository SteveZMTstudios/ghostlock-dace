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
            mem.append((S(mn), mt, mo, kflag))
    elif kind == 1:
        p += 4
    elif kind == 3:
        p += 12
    elif kind in (6, 13, 15, 19):
        p += (8 if kind in (6, 13) else 12) * vlen
    elif kind in (14, 17):
        p += 4
    types.append({"name": S(no), "kind": kind, "size": sot, "mem": mem})


def find(name, kind=(4, 5)):
    for idx, t in enumerate(types):
        if t and t["kind"] in kind and t["name"] == name:
            return idx, t
    return None, None


def dump(name, fields=None):
    idx, t = find(name)
    if not t:
        print("=== %s NOT FOUND ===" % name)
        return
    print("=== struct %s (id=%d) size=0x%x (%d) ===" % (name, idx, t["size"], t["size"]))
    for (mn, mt, mo, kf) in t["mem"]:
        off = (mo & 0xffffff) if kf else mo
        if fields is None or mn in fields:
            print("   %-28s off=0x%-5x bit=%d" % (mn, off // 8, off % 8))


WANT = ["prio", "normal_prio", "sched_task_group", "pi_lock", "pi_waiters",
        "pi_top_task", "pi_blocked_on", "pid", "tgid", "atomic_flags",
        "real_cred", "cred", "comm", "tasks", "seccomp", "thread_info", "stack",
        "usage", "uclamp_req", "uclamp"]
dump("task_struct", WANT)
dump("rt_mutex_waiter")
dump("mm_struct", ["mm_users", "mm_count", "context", "start_code", "arg_start"])
dump("cred")
_, t = find("task_struct")
if t:
    print("\ntask_struct member count = %d" % len(t["mem"]))
