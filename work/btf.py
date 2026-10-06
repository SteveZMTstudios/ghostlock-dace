#!/usr/bin/env python3
"""Minimal BTF parser: resolve struct member offsets from the kernel Image.

Reads the .BTF blob embedded in a raw arm64 Image and prints the bit offsets of
selected members of task_struct / rt_mutex_waiter / rt_mutex_base.
"""
import sys, struct

IMG = "E:/Users/Documents/Agent Workspace/security-audit/work/fw/kernel.bin"

KIND = {1: "INT", 2: "PTR", 3: "ARRAY", 4: "STRUCT", 5: "UNION", 6: "ENUM", 7: "FWD",
        8: "TYPEDEF", 9: "VOLATILE", 10: "CONST", 11: "RESTRICT", 12: "FUNC",
        13: "FUNC_PROTO", 14: "VAR", 15: "DATASEC", 16: "FLOAT", 17: "DECL_TAG",
        18: "TYPE_TAG", 19: "ENUM64"}

WANT = {
    "task_struct": ["pi_lock", "pi_blocked_on", "pi_waiters", "blocked_on", "pi_top_task", "prio", "normal_prio"],
    "rt_mutex_waiter": ["tree_entry", "pi_tree_entry", "task", "lock", "prio"],
    "rt_mutex_base": ["wait_lock", "waiters", "owner"],
    "futex_q": ["lock_ptr", "list", "pi_state", "key", "rt_waiter", "requeue_pi_wakeup", "task"],
    "futex_pi_state": ["refcount", "key", "pi_mutex", "owner", "list"],
}


def find_btf(data):
    magic = b"\x9f\xeb\x01\x00"
    start = 0
    while True:
        i = data.find(magic, start)
        if i < 0:
            return None
        hdr_len, type_off, type_len, str_off, str_len = struct.unpack_from("<5I", data, i + 4)
        if hdr_len == 24 and type_len > 0 and str_len > 0 and type_off == 0:
            return i, type_off, type_len, str_off, str_len
        start = i + 1


def parse(path):
    data = open(path, "rb").read()
    found = find_btf(data)
    if not found:
        print("no BTF blob found")
        return
    base, type_off, type_len, str_off, str_len = found
    print("BTF blob at image offset %#x (type_len=%#x str_len=%#x)" % (base, type_len, str_len))
    types = data[base + 24 + type_off: base + 24 + type_off + type_len]
    strs = data[base + 24 + str_off: base + 24 + str_off + str_len]

    def s(off):
        if off == 0:
            return ""
        e = strs.find(b"\x00", off)
        return strs[off:e].decode(errors="replace")

    off = 0
    tid = 1
    structs = {}
    while off < len(types):
        name_off, info, size = struct.unpack_from("<III", types, off)
        kind = (info >> 24) & 0x1F
        vlen = info & 0xFFFF
        name = s(name_off)
        off += 12
        members = []
        if kind in (4, 5):
            for _ in range(vlen):
                m_name, m_type, m_off = struct.unpack_from("<III", types, off)
                off += 12
                members.append((s(m_name), m_type, m_off))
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
        if kind in (4, 5) and name in WANT:
            structs[name] = (tid, size, members)
        tid += 1

    print("parsed %d BTF types" % (tid - 1))
    for name, wanted in WANT.items():
        if name not in structs:
            print("\n%s: NOT FOUND in BTF" % name)
            continue
        tid_, size, members = structs[name]
        print("\n%s (type_id=%d size=%d)" % (name, tid_, size))
        for m, _, m_off in members:
            if m in wanted:
                print("  %-16s bit_offset=%-6d byte_offset=%#x" % (m, m_off, m_off // 8))


if __name__ == "__main__":
    parse(sys.argv[1] if len(sys.argv) > 1 else IMG)
