import struct, sys

def info(p):
    try:
        d = open(p, 'rb').read()
    except Exception as e:
        return f"{p}\n   <cannot read: {e}>"
    if d[:4] != b'\x7fELF':
        return f"{p}\n   not ELF ({d[:4]!r}) size={len(d)}"
    cls = '64' if d[4] == 2 else '32'
    et = {2: 'EXEC', 3: 'DYN'}.get(struct.unpack_from('<H', d, 16)[0], '?')
    ma = {0xB7: 'aarch64', 0x28: 'arm'}.get(struct.unpack_from('<H', d, 18)[0], '?')
    e_shoff = struct.unpack_from('<Q', d, 40)[0]
    e_shnum = struct.unpack_from('<H', d, 60)[0]
    e_shstrndx = struct.unpack_from('<H', d, 62)[0]
    names = []
    if e_shoff and e_shnum:
        shstr, = struct.unpack_from('<Q', d, e_shoff + e_shstrndx * 64 + 24)
        for i in range(e_shnum):
            o = e_shoff + i * 64
            nm, = struct.unpack_from('<I', d, o)
            try:
                e = d.index(b'\x00', shstr + nm)
                names.append(d[shstr + nm:e].decode('utf-8', 'replace'))
            except Exception:
                names.append('?')
    # PT_INTERP?
    e_phoff = struct.unpack_from('<Q', d, 32)[0]
    e_phentsize = struct.unpack_from('<H', d, 54)[0]
    e_phnum = struct.unpack_from('<H', d, 56)[0]
    interp = None
    for i in range(e_phnum):
        o = e_phoff + i * e_phentsize
        t, = struct.unpack_from('<I', d, o)
        if t == 3:
            z, = struct.unpack_from('<Q', d, o + 8)
            interp = d[z:d.index(b'\x00', z)].decode()
    return (f"{p}\n   size={len(d)}  ELF{cls} {et} {ma}  "
            f".symtab={'.symtab' in names}  .strtab={'.strtab' in names}  "
            f"nsect={e_shnum}  PT_INTERP={interp}")

for p in sys.argv[1:]:
    print(info(p))
    print()
