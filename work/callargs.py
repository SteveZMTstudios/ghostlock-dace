#!/usr/bin/env python3
"""For each bl site inside a function, print the argument-setup window so we can
see where a stack local is passed (add x0/x1/x2, sp, #off) - in particular the
destination of copy_from_user."""
import re
import sys
import bisect
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN

ELF = "E:/Users/Documents/Agent Workspace/security-audit/work/fw/vmlinux.elf"
f = open(ELF, "rb")
e = ELFFile(f)
segs = [ph for ph in e.iter_segments() if ph["p_type"] == "PT_LOAD"]
SYM = {}
for s in e.get_section_by_name(".symtab").iter_symbols():
    if s.name and s.name not in SYM:
        SYM[s.name] = s
VAS = sorted((s["st_value"], n) for n, s in SYM.items() if s["st_value"])
VA = [v for v, _ in VAS]
md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)


def v2o(va):
    for ph in segs:
        v, sz, off = ph["p_vaddr"], ph["p_filesz"], ph["p_offset"]
        if v <= va < v + sz:
            return off + (va - v)
    return None


def who(a):
    i = bisect.bisect_right(VA, a) - 1
    if i < 0:
        return hex(a)
    v, n = VAS[i]
    return "%s+0x%x" % (n, a - v) if a != v else n


def dump(name, nwin=7):
    s = SYM.get(name)
    if not s:
        print(name, "NOT FOUND"); return
    va = s["st_value"]
    size = s["st_size"] or 0x2000
    f.seek(v2o(va))
    ins = list(md.disasm(f.read(min(size, 0x4000)), va))
    fr = 0
    for i in ins[:8]:
        m = re.match(r"sp, sp, #(0x[0-9a-f]+)", i.op_str)
        if i.mnemonic == "sub" and m:
            fr += int(m.group(1), 16)
    print("=== %s @%#x frame=%#x ===" % (name, va, fr))
    for k, i in enumerate(ins):
        if i.mnemonic != "bl" or not i.op_str.startswith("#"):
            continue
        tgt = int(i.op_str[1:], 0)
        tn = who(tgt)
        if not re.search(r"copy_(from|to)_user|check_object_size|_copy", tn):
            continue
        print("  bl %s   @+%#x" % (tn, i.address - va))
        for j in range(max(0, k - nwin), k + 1):
            q = ins[j]
            mark = " <<<" if ("sp, #" in q.op_str and q.mnemonic in ("add", "sub")) else ""
            print("       +0x%-5x %-8s %-32s%s" % (q.address - va, q.mnemonic, q.op_str, mark))
    print()


if __name__ == "__main__":
    for n in sys.argv[1:]:
        dump(n)
