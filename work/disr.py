#!/usr/bin/env python3
"""Disassemble an arbitrary VA range from the reconstructed vmlinux, annotating
branch targets and bl targets with the nearest symbol."""
import sys, re
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN

ELF = "E:/Users/Documents/Agent Workspace/security-audit/work/fw/vmlinux.elf"

f = open(ELF, "rb")
e = ELFFile(f)
segs = [ph for ph in e.iter_segments() if ph["p_type"] == "PT_LOAD"]
symtab = e.get_section_by_name(".symtab")
syms = []
for s in symtab.iter_symbols():
    if s["st_info"]["type"] == "STT_FUNC" and s.name and not s.name.startswith("__cfi"):
        syms.append((s["st_value"], s.name))
syms.sort()
addrs = [a for a, _ in syms]


def v2o(va):
    for ph in segs:
        v, sz, off = ph["p_vaddr"], ph["p_filesz"], ph["p_offset"]
        if v <= va < v + sz:
            return off + (va - v)
    return None


def sym_at(va):
    import bisect
    i = bisect.bisect_right(addrs, va) - 1
    if i < 0:
        return None, 0
    return syms[i][1], va - syms[i][0]


def main():
    start = int(sys.argv[1], 16)
    n = int(sys.argv[2], 16) if len(sys.argv) > 2 else 0x200
    off = v2o(start)
    if off is None:
        print("not mapped")
        return
    f.seek(off)
    code = f.read(n)
    md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
    base_sym, base_off = sym_at(start)
    print("=== %#x .. %#x   (inside %s+%#x) ===" % (start, start + n, base_sym, base_off))
    for i in md.disasm(code, start):
        op = i.op_str
        note = ""
        m = re.search(r"#(0x[0-9a-f]+)", op)
        if i.mnemonic in ("bl", "b", "b.eq", "b.ne", "cbz", "cbnz", "tbz", "tbnz") and m:
            tgt = int(m.group(1), 16)
            nm, d = sym_at(tgt)
            note = "  -> %s+%#x" % (nm, d) if nm else ""
            if i.mnemonic == "bl":
                note = "  ==> CALL %s+%#x" % (nm, d) if nm else ""
        print("  %#011x: %-9s %-34s%s" % (i.address, i.mnemonic, op, note))


main()
