#!/usr/bin/env python3
"""Exhaustively scan a kernel Image for accesses to byte offset 0x8b0
(task_struct.pi_blocked_on, per the image's own BTF) and classify each site by
tracking which instruction last wrote the base register.

Prints every hit; marks those inside rt-mutex / futex functions as RELEVANT.
"""
import struct, sys
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN
from capstone.arm64 import ARM64_OP_REG

BASE = "E:/Users/Documents/Agent Workspace/security-audit/work/fw/"
ELF_PATH, IMG_PATH = BASE + "vmlinux.elf", BASE + "kernel.bin"
PI_BLOCKED_ON = 0x8b0
RELEVANT = ("rt_mutex", "futex", "waiter", "pi_", "task_blocks")
WIN = 40  # instructions to look back for the base writer

f = open(ELF_PATH, "rb")
e = ELFFile(f)
segs = [ph for ph in e.iter_segments() if ph["p_type"] == "PT_LOAD"]
symtab = e.get_section_by_name(".symtab")
funcs = sorted((s["st_value"], s.name) for s in symtab.iter_symbols()
               if s.name and s["st_info"]["type"] == "STT_FUNC" and s["st_value"])
names = {v: n for v, n in funcs}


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


def read(va, n):
    for ph in segs:
        v, sz, off = ph["p_vaddr"], ph["p_filesz"], ph["p_offset"]
        if v <= va and va + n <= v + sz:
            f.seek(off + (va - v))
            return f.read(n)
    return None


md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
md.detail = True
img = open(IMG_PATH, "rb").read()
seg = max(segs, key=lambda p: p["p_filesz"])
start_va, size = seg["p_vaddr"], seg["p_filesz"]
blob = img[seg["p_offset"] - 0x1C0: seg["p_offset"] - 0x1C0 + size]

STORE_MASK, STORE_BASE = 0xFFFFFC00, 0xF9000000 | ((PI_BLOCKED_ON // 8) << 10)
hits = []
for i in range(0, len(blob) - 4, 4):
    w = struct.unpack_from("<I", blob, i)[0]
    if (w & STORE_MASK) == STORE_BASE:
        hits.append((start_va + i, (w >> 5) & 31, w & 31))

print("stores to [Xr, #%#x]: %d\n" % (PI_BLOCKED_ON, len(hits)))

for addr, rn, rt in hits:
    code = read(addr - WIN * 4, WIN * 4 + 4)
    insns = list(md.disasm(code, addr - WIN * 4)) if code else []
    writer = "?"
    base_ops = []
    for ins in insns[:-1]:
        if ins.operands and ins.operands[0].type == ARM64_OP_REG:
            if md.reg_name(ins.operands[0].reg) == "x%d" % rn:
                writer = "%s %s" % (ins.mnemonic, ins.op_str)
                base_ops = [i for i in insns if i.address <= ins.address][-3:]
    fn = owner(addr)
    kind = "CLEAR(xzr)" if rt == 31 else "SET(x%d)" % rt
    tag = "RELEVANT" if any(k in fn for k in RELEVANT) else ""
    print("%#013x %-11s %-28s base=x%-2d last-writer: %-34s %s"
          % (addr, kind, fn, rn, writer, tag))
    if tag:
        for ins in base_ops:
            print("            %#013x  %-8s %s" % (ins.address, ins.mnemonic, ins.op_str))
