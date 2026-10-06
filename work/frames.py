#!/usr/bin/env python3
"""Frame analysis for the ghostlock routes: compute per-function stack frames and
the SP offsets of the interesting locals (rt_mutex_waiter, fd_set buffer,
tcp_zerocopy_receive zc)."""
import re
import sys
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN

ELF = "E:/Users/Documents/Agent Workspace/security-audit/work/fw/vmlinux.elf"

f = open(ELF, "rb")
e = ELFFile(f)
segs = [ph for ph in e.iter_segments() if ph["p_type"] == "PT_LOAD"]
symtab = e.get_section_by_name(".symtab")
SYM = {}
for s in symtab.iter_symbols():
    if s.name and s.name not in SYM:
        SYM[s.name] = s
md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
md.detail = False


def v2o(va):
    for ph in segs:
        v, sz, off = ph["p_vaddr"], ph["p_filesz"], ph["p_offset"]
        if v <= va < v + sz:
            return off + (va - v)
    return None


def dis(name, maxlen=0x4000):
    s = SYM.get(name)
    if not s:
        return None
    va = s["st_value"]
    size = s["st_size"] or 0x400
    n = min(max(size, 0x40), maxlen)
    off = v2o(va)
    f.seek(off)
    code = f.read(n)
    return va, list(md.disasm(code, va))


def frame(ins):
    """Total frame: preindex stp x29,x30,[sp,#-N]! plus first sub sp,sp,#M."""
    pre = 0
    sub = 0
    sub_seen = False
    for i in ins:
        o = i.op_str
        if i.mnemonic == "stp" and re.search(r"x29, x30, \[sp, #-0x[0-9a-f]+\]!", o):
            m = re.search(r"#-0x([0-9a-f]+)\]", o)
            pre += int(m.group(1), 16)
        if not sub_seen and i.mnemonic == "sub" and re.match(r"sp, sp, #0x[0-9a-f]+", o):
            sub = int(re.search(r"#0x([0-9a-f]+)", o).group(1), 16)
            sub_seen = True
    return pre, sub, pre + sub


def adds(ins):
    out = []
    for i in ins:
        if i.mnemonic == "add":
            m = re.match(r"(x\d+), sp, #0x([0-9a-f]+)", i.op_str)
            if m:
                out.append((m.group(1), int(m.group(2), 16)))
    return out


def report(name):
    r = dis(name)
    if not r:
        print("%-34s NOT FOUND" % name)
        return
    va, ins = r
    pre, sub, tot = frame(ins)
    print("%-34s @%#x  frame: pre=%#x sub=%#x total=%#x   sp_imms=%s"
          % (name, va, pre, sub, tot, adds(ins)))
    return tot


def detail(name, pats, limit=400):
    r = dis(name)
    if not r:
        print("%s NOT FOUND" % name)
        return
    va, ins = r
    for i in ins:
        o = i.op_str
        for p in pats:
            if re.search(p, o):
                print("   %#x %-8s %s" % (i.address, i.mnemonic, o))
                break
    return


NAMES = ["__arm64_sys_pselect6", "do_pselect", "core_sys_select",
         "__arm64_sys_futex", "do_futex", "futex_wait_requeue_pi",
         "do_tcp_getsockopt", "tcp_zerocopy_receive", "do_ipv6_getsockopt",
         "futex_wait_setup", "rt_mutex_init_waiter"]

if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "detail":
        detail(sys.argv[2], [sys.argv[3]])
    else:
        for n in NAMES:
            report(n)
