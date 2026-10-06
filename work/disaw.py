#!/usr/bin/env python3
"""Dump disassembly of [sym+lo, sym+hi) with the offset of each instruction."""
import sys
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
md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)


def v2o(va):
    for ph in segs:
        if ph["p_vaddr"] <= va < ph["p_vaddr"] + ph["p_filesz"]:
            return ph["p_offset"] + (va - ph["p_vaddr"])
    return None


def sym_for(va):
    best = None
    for n, s in SYM.items():
        if s["st_value"] and s["st_value"] <= va:
            if best is None or s["st_value"] > SYM[best]["st_value"]:
                best = n
    return best


name = sys.argv[1]
lo = int(sys.argv[2], 0) if len(sys.argv) > 2 else 0
hi = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0x200
s = SYM[name]
base = s["st_value"]
f.seek(v2o(base + lo))
data = f.read(hi - lo)
for i in md.disasm(data, base + lo):
    off = i.address - base
    mark = "  <<<<< FAULT" if off == 0x4b8 else ""
    ann = ""
    if i.mnemonic == "bl" or i.mnemonic.startswith("b.") or i.mnemonic == "b":
        tgt = i.op_str
        if tgt.startswith("#"):
            a = int(tgt[1:], 0)
            n = sym_for(a)
            if n:
                ann = "  ; " + n + ("+0x%x" % (a - SYM[n]["st_value"]) if a != SYM[n]["st_value"] else "")
    print("  +0x%-6x %#010x  %-8s %s%s%s" % (off, i.address, i.mnemonic, i.op_str, ann, mark))
