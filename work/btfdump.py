import sys, struct
ELF = r"E:/Users/Documents/Agent Workspace/security-audit/work/fw/vmlinux.elf"
data = open(ELF,"rb").read()
i = data.find(b"\x9f\xeb\x01\x00")
while i >= 0:
    hdr_len, type_off, type_len, str_off, str_len = struct.unpack_from("<5I", data, i+4)
    if 0x10 <= hdr_len <= 0x40 and type_len > 1000:
        break
    i = data.find(b"\x9f\xeb\x01\x00", i+1)
print("BTF at 0x%x hdr_len=%d type_len=%d str_len=%d" % (i,hdr_len,type_len,str_len))
tb = i + hdr_len
types_blob = data[tb+type_off : tb+type_off+type_len]
strs = data[tb+str_off : tb+str_off+str_len]
def S(o):
    if o == 0 or o >= len(strs): return ""
    e = strs.find(b"\0", o)
    return strs[o:e].decode("utf-8","replace")
KIND = {1:"INT",2:"PTR",3:"ARRAY",4:"STRUCT",5:"UNION",6:"ENUM",7:"FWD",8:"TYPEDEF",9:"VOLATILE",10:"CONST",11:"RESTRICT",12:"FUNC",13:"FUNC_PROTO",14:"VAR",15:"DATASEC",16:"FLOAT",17:"DECL_TAG",18:"TYPE_TAG",19:"ENUM64"}
types = [None]
p = 0
while p < len(types_blob):
    name_off, info, size_or_type = struct.unpack_from("<III", types_blob, p)
    p += 12
    vlen = info & 0xffff
    kind = (info >> 24) & 0x1f
    kflag = (info >> 31) & 1
    extra = b""
    members = []
    if kind in (4,5):
        for _ in range(vlen):
            m_name, m_type, m_off = struct.unpack_from("<III", types_blob, p); p += 12
            # kflag=1 -> offset is bitfield: bits 0-23 bit offset, 24-31 size
            members.append((S(m_name), m_type, m_off, kflag))
    elif kind == 1:
        p += 4
    elif kind == 3:
        p += 12
    elif kind in (6,):
        p += 8*vlen
    elif kind == 13:
        p += 8*vlen
    elif kind == 19:
        p += 12*vlen
    elif kind in (14,17):
        p += 4
    elif kind == 15:
        p += 12*vlen
    types.append({"name":S(name_off),"kind":kind,"size":size_or_type,"members":members,"vlen":vlen})
print("types:", len(types)-1)
for target in ["rt_mutex_waiter","rb_node","rt_mutex_base","rt_mutex","ww_acquire_ctx"]:
    for idx,t in enumerate(types):
        if t and t["kind"] in (4,5) and t["name"]==target:
            print("\n=== struct %s (id=%d) size=0x%x (%d bytes) ===" % (target, idx, t["size"], t["size"]))
            for (mn,mt,mo,kf) in t["members"]:
                if kf:
                    bitoff = mo & 0xffffff; bitsz = mo >> 24
                    print("  %-28s type=%-6d byte=0x%-4x bit=%d (+%db)" % (mn, mt, bitoff//8, bitoff%8, bitsz))
                else:
                    print("  %-28s type=%-6d off=0x%x" % (mn, mt, mo//8))
            break
    else:
        print("\n=== struct %s NOT FOUND ===" % target)
