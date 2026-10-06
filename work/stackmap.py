#!/usr/bin/env python3
"""Locate stack-local ADDRESSES that get stored elsewhere (i.e. &local handed out
by pointer).  This is how we find rt_waiter: futex_wait_requeue_pi does
"q.rt_waiter = &rt_waiter", so the &local is materialised with add xN, sp, #off
and then stored into the futex_q local (or into another struct)."""
import re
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
        v, sz, off = ph["p_vaddr"], ph["p_filesz"], ph["p_offset"]
        if v <= va < v + sz:
            return off + (va - v)
    return None


def dis(name, maxlen=0x4000):
    s = SYM.get(name)
    if not s:
        return None, None
    va = s["st_value"]
    size = s["st_size"] or 0x1000
    n = min(max(size, 0x40), maxlen)
    f.seek(v2o(va))
    return va, list(md.disasm(f.read(n), va))


def frame(va, ins):
    total = 0
    for i in ins[:8]:
        o = i.op_str.replace(" ", "")
        m = re.match(r"sp,sp,#(0x[0-9a-f]+)", o)
        if i.mnemonic == "sub" and m:
            total += int(m.group(1), 16)
        m = re.match(r"x29,x30,\[sp,#-(0x[0-9a-f]+)\]!", o)
        if i.mnemonic == "stp" and m:
            total += int(m.group(1), 16)
    return total


def scan(name):
    va, ins = dis(name)
    if ins is None:
        print("%-32s NOT FOUND" % name)
        return None
    fr = frame(va, ins)
    print("%-32s @%#x frame=%#x" % (name, va, fr))
    last = None
    for i in ins:
        m = re.match(r"(x\d+), sp, #(0x[0-9a-f]+)", i.op_str)
        if i.mnemonic == "add" and m:
            last = (m.group(1), int(m.group(2), 16), i.address)
            continue
        if last is None:
            continue
        reg, off, a = last
        # store of that register anywhere (stp/str)
        if i.mnemonic in ("str", "stp") and re.search(r"\b%s\b" % reg, i.op_str):
            print("      &sp+%#-5x -> %s   @%#x/%#x   %s %s"
                  % (off, i.op_str, i.address, i.address - va, i.mnemonic, i.op_str))
            last = None
        elif i.address - a > 0x20:
            last = None
    print()
    return fr


if __name__ == "__main__":
    for n in sys.argv[1:]:
        scan(n)
