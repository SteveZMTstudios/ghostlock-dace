import struct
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
def dump(name, want=None):
    for idx,t in enumerate(types):
        if t and t["kind"] in (4,5) and t["name"]==name:
            print("\n=== %s size=0x%x (%d) ===" % (name,t["size"],t["size"]))
            for (mn,mt,mo,kf) in t["mem"]:
                off = (mo & 0xffffff) if kf else mo
                if want is None or any(w in mn for w in want):
                    print("   %-26s off=0x%-4x bit=%d" % (mn, off//8, off%8))
            return t["size"]
    print("\n=== %s NOT FOUND ===" % name); return None
dump("page", None)          # 完整（5.15 slab_cache 在 page union 里）
dump("slab", None)
dump("mm_struct", ["mmap_base","pgd","mm_users","mm_count","start_code","arg_start","mmap_lock","context","def_flags"])
dump("kmem_cache", ["size","object_size"])
print("\n--- 搜索含 slab_cache 字段的结构体 ---")
for idx,t in enumerate(types):
    if t and t["kind"]==4:
        for (mn,mt,mo,kf) in t["mem"]:
            if mn=="slab_cache":
                off=(mo&0xffffff) if kf else mo
                print("   %s.slab_cache @ 0x%x (struct size=0x%x)" % (t["name"], off//8, t["size"]))
print("\n--- 所有含 'slab' 命名的结构体 ---")
for t in types:
    if t and t["kind"]==4 and t["name"].startswith("slab"):
        print("   %s size=0x%x" % (t["name"], t["size"]))
