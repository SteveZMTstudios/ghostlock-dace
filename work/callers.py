#!/usr/bin/env python3
"""Find all call sites (BL) of a symbol in a kernel Image and show the
instruction window before each call, so argument provenance can be inspected."""
import struct, sys
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN

BASE = "E:/Users/Documents/Agent Workspace/security-audit/work/fw/"
ELF_PATH, IMG_PATH = BASE + "vmlinux.elf", BASE + "kernel.bin"
WIN = int(sys.argv[2]) if len(sys.argv) > 2 else 18

f = open(ELF_PATH, "rb")
e = ELFFile(f)
segs = [ph for ph in e.iter_segments() if ph["p_type"] == "PT_LOAD"]
symtab = e.get_section_by_name(".symtab")
info = {s.name: (s["st_value"], s["st_info"]["type"]) for s in symtab.iter_symbols() if s.name}
funcs = sorted((v, n) for n, (v, t) in info.items() if t == "STT_FUNC" and v)


def owner(addr):
    lo, hi, best = 0, len(funcs) - 1, None
    while lo <= hi:
        mid = (lo + hi) // 2
        if funcs[mid][0] <= addr:
            best = funcs[mid][1]
            lo = mid + 1
        else:
            hi = mid - 1
    return best or "<unknown>"


target_name = sys.argv[1]
tva = info[target_name][0]
print("call sites of %s (@ %#x):\n" % (target_name, tva))

md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
md.detail = True
img = open(IMG_PATH, "rb").read()
seg = max(segs, key=lambda p: p["p_filesz"])
start_va, size = seg["p_vaddr"], seg["p_filesz"]
blob = img[seg["p_offset"] - 0x1C0: seg["p_offset"] - 0x1C0 + size]

hits = []
for i in range(0, len(blob) - 4, 4):
    w = struct.unpack_from("<I", blob, i)[0]
    if (w & 0xFC000000) == 0x94000000:
        imm = w & 0x03FFFFFF
        if imm & 0x02000000:
            imm -= 0x04000000
        if start_va + i + imm * 4 == tva:
            hits.append(start_va + i)

print("total: %d\n" % len(hits))
for addr in hits:
    code = img[max(0, addr - start_va - WIN * 4): addr - start_va + 4]
    va0 = addr - min(WIN * 4, addr - start_va)
    insns = list(md.disasm(code, va0))
    print("--- call at %#x inside %s ---" % (addr, owner(addr)))
    for ins in insns:
        mark = ""
        if ins.op_str.startswith("x1,") or "x1, " in ins.op_str:
            mark = "   [x1 = waiter]"
        print("    %#013x  %-8s %s%s" % (ins.address, ins.mnemonic, ins.op_str, mark))
    print()
