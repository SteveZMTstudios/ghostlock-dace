import struct, sys
ELF = r"E:/Users/Documents/Agent Workspace/security-audit/work/fw/vmlinux.elf"
data = open(ELF,"rb").read()
i = data.find(b"\x9f\xeb\x01\x00")
while i >= 0:
    hdr_len, type_off, type_len, str_off, str_len = struct.unpack_from("<5I", data, i+4)
    if 0x10 <= hdr_len <= 0x40 and type_len > 1000: break
    i = data.find(b"\x9f\xeb\x01\x00", i+1)
tb = i + hdr_len
blob = data[tb+type_off : tb+type_off+type_len]
strs = data[tb+str_off : tb+str_off+str_len]
def S(o):
    if o == 0 or o >= len(strs): return ""
    return strs[o:strs.find(b"\0",o)].decode("utf-8","replace")
types=[None]; p=0
while p < len(blob):
    no, info, sot = struct.unpack_from("<III", blob, p); p += 12
    vlen = info & 0xffff; kind = (info>>24)&0x1f; kflag=(info>>31)&1
    mem=[]
    if kind in (4,5):
        for _ in range(vlen):
            mn,mt,mo = struct.unpack_from("<III", blob, p); p+=12
            mem.append((S(mn),mt,mo,kflag))
    elif kind==1: p+=4
    elif kind==3: p+=12
    elif kind in (6,13,15,19): p += (8 if kind in (6,13) else 12)*vlen
    elif kind in (14,17): p+=4
    types.append({"name":S(no),"kind":kind,"size":sot,"mem":mem})

def tname(idx):
    if idx == 0 or idx >= len(types): return "<void>"
    t = types[idx]
    if not t: return "<?>"
    n = t["name"]
    k = t["kind"]
    kn = {1:"INT",2:"PTR",3:"ARRAY",4:"STRUCT",5:"UNION",6:"ENUM",7:"FWD",8:"TYPEDEF",
          9:"VOLATILE",10:"CONST",11:"RESTRICT",12:"FUNC",13:"FUNC_PROTO",14:"VAR",
          15:"DATASEC",16:"FLOAT",17:"DECL_TAG",18:"TYPE_TAG",19:"ENUM64"}.get(k,str(k))
    return "%s(%s)" % (n or "<anon>", kn)

def show(name, only=None):
    for idx,t in enumerate(types):
        if t and t["kind"] in (4,5) and t["name"]==name:
            print("\n=== %s  size=0x%x ===" % (name, t["size"]))
            for (mn,mt,mo,kf) in t["mem"]:
                off = (mo & 0xffffff) if kf else mo
                if only and not any(w in mn for w in only): continue
                print("   +0x%-4x (bit %d)  %-30s : %s" % (off//8, off%8, mn, tname(mt)))
            return t["size"]
    print("\n=== %s NOT FOUND ===" % name); return None

for n in ["rb_node","rb_root","rb_root_cached","raw_spinlock","spinlock","arch_spinlock",
          "rt_mutex_base","rt_mutex","rt_mutex_waiter","ww_acquire_ctx","optimistic_spin_queue"]:
    show(n)
show("task_struct", ["pi_lock","pi_waiters","pi_top_task","pi_blocked_on","prio","normal_prio",
                     "sched_task_group","usage","pid","tgid","atomic_flags","real_cred","cred",
                     "comm","tasks","seccomp","stack","on_cpu","on_rq","wake_entry"])

if __name__ == "__main__":
    want = sys.argv[1] if len(sys.argv) > 1 else "mm_struct"
    lo = int(sys.argv[2], 0) if len(sys.argv) > 2 else 0
    hi = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0x400
    for t in types:
        if t and t["name"] == want and t["mem"]:
            print("=== %s size=0x%x ===" % (want, t["size"]))
            for mn, mt, mo, kf in t["mem"]:
                if lo <= mo < hi:
                    print("  +0x%03x %-28s type=%s" % (mo, mn, tname(mt)))
            break
