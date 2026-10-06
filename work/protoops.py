#!/usr/bin/env python3
"""Resolve the ops-table entries of inet_stream_ops / inet_dgram_ops so we can
identify which function the indirect sock->ops->getsockopt lands on, then report
its prologue frame.  LTO renamed inet_getsockopt, so the symbol table is no help;
the data section still holds the real pointer."""
import re
import struct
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
        return "?"
    v, n = VAS[i]
    return "%s+0x%x" % (n, a - v) if a != v else n


def frame(va, n=8):
    o = v2o(va)
    if o is None:
        return None, []
    f.seek(o)
    ins = list(md.disasm(f.read(0x60), va))
    tot = 0
    for i in ins[:n]:
        m = re.match(r"x29, x30, \[sp, #-(0x[0-9a-f]+)\]!", i.op_str)
        if i.mnemonic == "stp" and m:
            tot += int(m.group(1), 16)
        m = re.match(r"sp, sp, #(0x[0-9a-f]+)", i.op_str)
        if i.mnemonic == "sub" and m:
            tot += int(m.group(1), 16)
    return tot, ins


def dump_ops(name, nptr=34):
    s = SYM[name]
    o = v2o(s["st_value"])
    f.seek(o)
    raw = f.read(nptr * 8)
    print("=== %s @%#x ===" % (name, s["st_value"]))
    for k in range(nptr):
        v = struct.unpack_from("<Q", raw, k * 8)[0]
        if v < 0xffffff8000000000:
            continue
        fr, _ = frame(v)
        print("  [%2d] off=%#5x  %#018x  %-40s frame=%s"
              % (k, k * 8, v, who(v), ("%#x" % fr) if fr is not None else "?"))


if __name__ == "__main__":
    for n in ["inet_stream_ops", "inet_dgram_ops", "inet_sockraw_ops", "tcp_prot"]:
        if n in SYM:
            dump_ops(n)
        else:
            print(n, "MISSING")
