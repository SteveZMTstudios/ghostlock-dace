#!/usr/bin/env python3
"""Dump disassembly of an explicit VA range: disva.py 0xSTART [len]"""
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
import bisect
VAS = [v for v, _ in SORTED]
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


start = int(sys.argv[1], 0)
ln = int(sys.argv[2], 0) if len(sys.argv) > 2 else 0x80
f.seek(v2o(start))
data = f.read(ln)
for ins in md.disasm(data, start):
    w = who(ins.address)
    ann = "   ; %s+0x%x" % (w[1], ins.address - w[0]) if w else ""
    print("  %#x  +0x%-5x %-8s %-34s%s" % (ins.address, ins.address - start,
                                           ins.mnemonic, ins.op_str, ann))
