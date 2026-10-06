#!/usr/bin/env python3
"""Dump annotated disassembly for a symbol, focused on stack-frame evidence."""
import re, sys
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


def run(name, mode):
    s = SYM.get(name)
    va = s["st_value"]
    size = s["st_size"] or 0x400
    f.seek(v2o(va))
    ins = list(md.disasm(f.read(size), va))
    for i in ins:
        o = i.op_str
        keep = False
        if mode == "sp":
            keep = ("sp, #" in o and i.mnemonic in ("add", "sub")) or \
                   ("[sp" in o and i.mnemonic in ("stp", "str", "stur"))
        else:
            keep = i.mnemonic in ("add", "sub", "mov", "stp", "bl", "mrs", "str", "ldr")
        if keep:
            print("  %#08x  %-8s %s" % (i.address, i.mnemonic, o))


if __name__ == "__main__":
    run(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else "sp")
