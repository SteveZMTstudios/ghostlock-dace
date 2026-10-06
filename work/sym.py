#!/usr/bin/env python3
"""Audit helper: validate the reconstructed ELF's address mapping, query symbols,
and disassemble functions from an arm64 kernel Image.

Usage:
  sym.py report
  sym.py dis <symbol> [max_bytes]
"""
import sys, re
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN

BASE = "E:/Users/Documents/Agent Workspace/security-audit/work/fw/"
ELF_PATH = BASE + "vmlinux.elf"
IMG_PATH = BASE + "kernel.bin"

VALIDATE_SYMS = ["linux_banner", "_text", "remove_waiter", "task_blocks_on_rt_mutex",
                 "rt_mutex_adjust_prio_chain", "mark_wakeup_next_waiter", "rt_mutex_slowlock",
                 "rt_mutex_lock", "rt_mutex_unlock", "futex_lock_pi", "futex_unlock_pi",
                 "futex_wait_requeue_pi", "prctl_set_mm_map", "__arm64_sys_prctl",
                 "call_usermodehelper", "selinux_state", "rt_mutex_handle_deadlock"]

NEEDED_MITIGATION = ["__cfi_rt_mutex_lock", "__cfi_rt_mutex_unlock", "__cfi_futex_lock_pi"]


def load():
    f = open(ELF_PATH, "rb")
    e = ELFFile(f)
    segs = [ph for ph in e.iter_segments() if ph["p_type"] == "PT_LOAD"]
    symtab = e.get_section_by_name(".symtab")
    syms = {}
    for s in symtab.iter_symbols():
        if s.name and s.name not in syms:
            syms[s.name] = s
    return f, e, segs, syms


def vaddr_to_off(segs, va):
    for ph in segs:
        v, sz, off = ph["p_vaddr"], ph["p_filesz"], ph["p_offset"]
        if v <= va < v + sz:
            return off + (va - v)
    return None


def read_at(f, va, segs, n):
    off = vaddr_to_off(segs, va)
    if off is None:
        return None
    f.seek(off)
    return f.read(n)


def report():
    f, e, segs, syms = load()
    img = open(IMG_PATH, "rb").read()
    print("PT_LOAD segments (vaddr, filesz, off, flags):")
    for ph in segs:
        print("  %#x  %#x  %#x  %s" % (ph["p_vaddr"], ph["p_filesz"], ph["p_offset"], ph["p_flags"]))
    print("\nsymbol count: %d" % len(syms))

    exp = img.find(b"Linux version 5.15.144")
    print("\n== mapping self-check via linux_banner ==")
    for name in ("linux_banner", "_text", "start_kernel"):
        s = syms.get(name)
        if not s:
            print("  %-14s MISSING" % name)
            continue
        va = s["st_value"]
        off = vaddr_to_off(segs, va)
        extra = ""
        if name == "linux_banner" and off is not None:
            extra = "  image_offset(version_string)=%#x  MATCH=%s" % (exp, off == exp)
        print("  %-14s vaddr=%#x  elf_off=%s%s" % (name, va, hex(off) if off else None, extra))

    print("\n== symbols of interest ==")
    for name in VALIDATE_SYMS + NEEDED_MITIGATION:
        s = syms.get(name)
        if s:
            print("  PRESENT %-28s %#018x size=%s" % (name, s["st_value"], s["st_size"]))
        else:
            print("  ABSENT  %-28s" % name)

    print("\n== any remove_waiter-like symbols ==")
    for n in sorted(syms):
        if "waiter" in n and not n.startswith("__cfi"):
            print("  %s  %#x" % (n, syms[n]["st_value"]))


def dis(name, maxbytes=4096):
    f, e, segs, syms = load()
    s = syms.get(name)
    if not s:
        print("symbol %s not found" % name)
        return
    va = s["st_value"]
    size = s["st_size"] or maxbytes
    code = read_at(f, va, segs, min(size, maxbytes))
    md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
    md.detail = True
    rev = {t["st_value"]: n for n, t in syms.items() if t["st_info"]["type"] == "STT_FUNC"}
    print("== %s @ %#x, %d bytes ==" % (name, va, len(code)))
    for i in md.disasm(code, va):
        note = ""
        op = i.op_str
        if "sp_el0" in op and i.mnemonic == "mrs":
            note = "   <== current (THREAD_INFO_IN_TASK)"
        if i.mnemonic in ("str", "stur") and re.search(r"\b(wzr|xzr)\b", op):
            note = "   <== store zero (candidate field clear)"
        if i.mnemonic == "bl":
            m = re.search(r"#(0x[0-9a-f]+)", op)
            if m:
                nm = rev.get(int(m.group(1), 16))
                note = ("   <== call %s" % nm) if nm else ""
        print("  %#07x: %-10s %s%s" % (i.address, i.mnemonic, op, note))


if __name__ == "__main__":
    if sys.argv[1] == "report":
        report()
    elif sys.argv[1] == "dis":
        dis(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 4096)
