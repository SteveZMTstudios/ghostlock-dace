#!/usr/bin/env python3
"""Dump disassembly of a VA range with call targets resolved and symbol boundaries."""
import sys
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN

ELF = "E:/Users/Documents/Agent Workspace/security-audit/work/fw/vmlinux.elf"
f = open(ELF, "rb")
e = ELFFile(f)
segs = [ph for ph in e.iter_segments() if ph["p_type"] == "PT_LOAD"]
SYM = {}
for s in e.get_section_by_name(".symtab").iter_symbols():
    if s.name and s["st_value"]:
        SYM.setdefault(s.name, s["st_value"])
SORTED = sorted((v, k) for k, v in SYM.items())
VAS = [v for v, _ in SORTED]
import bisect
md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)


def v2o(va):
    for ph in segs:
        if ph["p_vaddr"] <= va < ph["p_vaddr"] + ph["p_filesz"]:
            return ph["p_offset"] + (va - ph["p_vaddr"])
    return None


def who(va):
    i = bisect.bisect_right(VAS, va) - 1
    if i < 0:
        return None
    return SORTED[i]


def dump(name, limit=0x1200):
    base = SYM[name]
    nxt = None
    i = bisect.bisect_right(VAS, base)
    if i < len(VAS):
        nxt = VAS[i]
    size = limit if nxt is None else min(limit, nxt - base)
    print("=== %s @ %#x size<=0x%x ===" % (name, base, size))
    f.seek(v2o(base))
    for ins in md.disasm(f.read(size), base):
        off = ins.address - base
        ann = ""
        if ins.mnemonic in ("bl", "b", "b.eq", "b.ne", "b.lt", "b.gt", "b.le", "b.ge",
                            "cbz", "cbnz", "tbz", "tbnz") and ins.op_str.startswith("#"):
            a = int(ins.op_str[1:], 0)
            w = who(a)
            if w:
                ann = "   ; %s+0x%x" % (w[1], a - w[0]) if a != w[0] else "   ; " + w[1]
        elif ins.mnemonic == "adrp":
            ann = "   ; %#x" % (int(ins.op_str.split("#")[1], 0))
        print("  +0x%-5x %-8s %-34s%s" % (off, ins.mnemonic, ins.op_str, ann))


if __name__ == "__main__":
    for a in sys.argv[1:]:
        if a.startswith("0x"):
            print("VA", a)
        else:
            dump(a, 0x1400)
        print()
