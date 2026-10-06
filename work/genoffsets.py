"""Generate a GhostLock offsets.h entry for Mobvoi dace / TicWatch Pro 5.

Sources (all local, offline):
  * work/fw/vmlinux.elf  -- kallsyms recovered from the *device's own* boot.img kernel
                            (155,922 symbols; base verified against linux_banner byte offset)
  * BTF inside that same image -- exact struct field offsets for this build

Base: _text = 0xffffffc008000000  (verified: linux_banner sym vaddr - file offset == 0)
"""
import struct
from elftools.elf.elffile import ELFFile

ELF = r"E:/Users/Documents/Agent Workspace/security-audit/work/fw/vmlinux.elf"
REL = "5.15.144-android13-8-gc8ae98590581-ab151"

f = open(ELF, "rb")
e = ELFFile(f)
symtab = e.get_section_by_name(".symtab")

# ---- 1) symbol addresses -------------------------------------------------
want = ["init_task", "init_cred", "root_task_group", "selinux_state",
        "selinux_blob_sizes", "security_hook_heads", "nfulnl_logger",
        "loggers", "sysctl_bootid", "_text"]
sym = {}
for s in symtab.iter_symbols():
    if s.name in want and s.name not in sym:
        sym[s.name] = s["st_value"]

base = sym["_text"]
print("base(_text) = %#x" % base)
missing = [w for w in want if w not in sym]
print("symbols found: %d/%d   missing: %s" % (len(sym), len(want), missing or "none"))

def off(name):
    return sym[name] - base if name in sym else None

sym_off = {
    "off_init_task":          off("init_task"),
    "off_init_cred":          off("init_cred"),
    "off_root_task_group":    off("root_task_group"),
    "off_selinux_enforcing":  off("selinux_state"),
    "off_selinux_blob_sizes": off("selinux_blob_sizes"),
    "off_security_hook_heads": off("security_hook_heads"),
    # extractor derives loggers_0_1 as (loggers + 0x10) - base
    "off_slide_nfulnl_logger": off("nfulnl_logger"),
    "off_slide_loggers_0_1":   (off("loggers") + 0x10) if "loggers" in sym else None,
    "off_slide_boot_id":       off("sysctl_bootid"),
}

# ---- 2) BTF struct fields -----------------------------------------------
data = open(ELF, "rb").read()
i = data.find(b"\x9f\xeb\x01\x00")
while i >= 0:
    hdr_len, type_off, type_len, str_off, str_len = struct.unpack_from("<5I", data, i + 4)
    if 0x10 <= hdr_len <= 0x40 and type_len > 1000:
        break
    i = data.find(b"\x9f\xeb\x01\x00", i + 1)
tb = i + hdr_len
blob = data[tb + type_off: tb + type_off + type_len]
strs = data[tb + str_off: tb + str_off + str_len]

def S(o):
    if o == 0 or o >= len(strs):
        return ""
    return strs[o:strs.find(b"\0", o)].decode("utf-8", "replace")

types = [None]
p = 0
while p < len(blob):
    no, info, sot = struct.unpack_from("<III", blob, p)
    p += 12
    vlen = info & 0xffff
    kind = (info >> 24) & 0x1f
    kflag = (info >> 31) & 1
    mem = []
    if kind in (4, 5):
        for _ in range(vlen):
            mn, mt, mo = struct.unpack_from("<III", blob, p)
            p += 12
            mem.append((S(mn), mt, mo, kflag))
    elif kind == 1:
        p += 4
    elif kind == 3:
        p += 12
    elif kind in (6, 13):
        p += 8 * vlen
    elif kind == 15:
        p += 12 * vlen
    elif kind == 19:
        p += 12 * vlen
    elif kind in (14, 17):
        p += 4
    types.append({"name": S(no), "kind": kind, "size": sot, "mem": mem})

def struct_members(name):
    for t in types:
        if t and t["kind"] == 4 and t["name"] == name:
            return {(mn, ): ((mo & 0xffffff) if kf else mo) // 8
                    for (mn, mt, mo, kf) in t["mem"]}, t["size"]
    return None, None

ts, ts_size = struct_members("task_struct")
mm, mm_size = struct_members("mm_struct")
print("task_struct size = %#x" % ts_size)
print("mm_struct   size = %#x  -> SLUB stride ALIGN(0x%x, 64) = %#x"
      % (mm_size, mm_size, (mm_size + 63) & ~63))

# extractor's field names -> this build's actual member names
FIELD_MAP = [
    ("task_prio", "prio"), ("task_normal_prio", "normal_prio"),
    ("task_sched_task_group", "sched_task_group"),
    ("task_pi_lock", "pi_lock"), ("task_pi_waiters", "pi_waiters"),
    ("task_pi_top_task", "pi_top_task"), ("task_pi_blocked_on", "pi_blocked_on"),
    ("task_pid", "pid"), ("task_tgid", "tgid"), ("task_atomic_flags", "atomic_flags"),
    ("task_real_cred", "real_cred"), ("task_cred", "cred"),
    ("task_comm", "comm"), ("task_tasks", "tasks"), ("task_seccomp", "seccomp"),
]
fields = {}
for macro, member in FIELD_MAP:
    v = ts.get((member, ))
    fields[macro] = v

# ---- 3) emit ------------------------------------------------------------
out = []
out.append('/* %s -- Mobvoi dace / TicWatch Pro 5 (SW5100) */' % REL)
out.append('/* generated offline from the device\'s own boot.img kernel artifacts */')
out.append('OFFSETS_ENTRY(')
out.append('    "%s",' % REL)
out.append('    STRUCT_OFFSETS_6_1,')          # compact waiter, BTF-verified
out.append('    .compact_waiter = 1,')
out.append('    .mm_struct_sz = 0x%X,' % ((mm_size + 63) & ~63))
out.append('    .pselect_waiter_shift = -2,   /* TCP route is the default for compact */')
for k in ["off_init_task", "off_init_cred", "off_root_task_group",
          "off_selinux_enforcing", "off_selinux_blob_sizes", "off_security_hook_heads",
          "off_slide_nfulnl_logger", "off_slide_loggers_0_1", "off_slide_boot_id"]:
    v = sym_off.get(k)
    out.append('    .%s = %s,' % (k, ("0x%08X" % v) if v is not None else "0x00000000"))
out.append('),')
out.append('')
out.append('/* per-build struct offsets (BTF, this image) */')
for macro, _ in FIELD_MAP:
    v = fields[macro]
    out.append('/*  %-24s = %s */' % (macro, ("0x%X" % v) if v is not None else "MISSING"))

text = "\n".join(out)
print("\n" + "=" * 70)
print(text)
open(r"E:/Users/Documents/Agent Workspace/security-audit/work/dace-offsets.h", "w").write(text + "\n")
print("=" * 70)
print("written -> work/dace-offsets.h")
