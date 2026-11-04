#!/usr/bin/env python3
"""Offline reader for the vendor_dlkm modules extracted from the OTA package.

Two things are wanted from each .ko:
  * __versions -- struct modversion_info { u64 crc; char name[56]; } -- which is
    this kernel's CRC for every symbol the module imports.  Harvesting these
    from 260 shipped modules rebuilds most of a Module.symvers, which is the
    only way to build a loadable module without the kernel tree.
  * .modinfo -- vermagic, so a module we build can be given the exact string.

No external tools; the ELF64 section table is parsed directly.
"""
import os
import struct
import sys

MODULE_NAME_LEN = 56
MODVERSION_SIZE = 8 + MODULE_NAME_LEN


def sections(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise ValueError("not ELF64 little-endian")
    e_shoff = struct.unpack_from("<Q", data, 0x28)[0]
    e_shentsize = struct.unpack_from("<H", data, 0x3A)[0]
    e_shnum = struct.unpack_from("<H", data, 0x3C)[0]
    e_shstrndx = struct.unpack_from("<H", data, 0x3E)[0]
    raw = []
    for i in range(e_shnum):
        o = e_shoff + i * e_shentsize
        name, stype, flags, addr, off, size, link, info, align, entsize = struct.unpack_from(
            "<IIQQQQIIQQ", data, o)
        raw.append((name, stype, off, size))
    strtab_off = raw[e_shstrndx][2]
    out = {}
    for name, stype, off, size in raw:
        end = data.index(b"\0", strtab_off + name)
        sname = data[strtab_off + name:end].decode("utf-8", "replace")
        out[sname] = data[off:off + size]
    return out


def versions(secs):
    """[(symbol, crc)] from __versions, in section order."""
    blob = secs.get("__versions")
    if not blob:
        return []
    out = []
    for i in range(0, len(blob) - MODVERSION_SIZE + 1, MODVERSION_SIZE):
        crc = struct.unpack_from("<Q", blob, i)[0]
        name = blob[i + 8:i + MODVERSION_SIZE].split(b"\0")[0].decode("utf-8", "replace")
        out.append((name, crc))
    return out


def modinfo(secs):
    blob = secs.get(".modinfo") or b""
    out = {}
    for line in blob.split(b"\0"):
        if b"=" in line:
            k, _, v = line.partition(b"=")
            out.setdefault(k.decode("utf-8", "replace"), v.decode("utf-8", "replace"))
    return out


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "mods/lib/modules"
    crcs = {}
    conflicts = []
    vermagic = {}
    total_entries = 0
    for name in sorted(os.listdir(root)):
        if not name.endswith(".ko"):
            continue
        path = os.path.join(root, name)
        try:
            secs = sections(path)
        except Exception as exc:                       # noqa: BLE001
            print(f"  skip {name}: {exc}")
            continue
        mi = modinfo(secs)
        vermagic.setdefault(mi.get("vermagic", "?"), []).append(name)
        for sym, crc in versions(secs):
            total_entries += 1
            if sym in crcs and crcs[sym] != crc:
                conflicts.append((sym, crcs[sym], crc, name))
            else:
                crcs[sym] = crc
    print(f"modules with __versions entries: {total_entries}, unique symbols: {len(crcs)}")
    print(f"conflicting CRC for the same symbol: {len(conflicts)}")
    for c in conflicts[:10]:
        print("   CONFLICT", c[0], hex(c[1]), hex(c[2]), c[3])
    print("vermagic buckets:")
    for v, mods in sorted(vermagic.items(), key=lambda kv: -len(kv[1])):
        print(f"   {v!r}  x{len(mods)}")
    for probe in ("_printk", "printk", "memset", "snprintf", "kallsyms_lookup_name",
                  "register_kprobe", "call_usermodehelper", "kern_path"):
        if probe in crcs:
            print(f"   have {probe} -> {hex(crcs[probe])}")
    with open("symvers.csv", "w", encoding="utf-8") as f:
        for sym, crc in sorted(crcs.items()):
            f.write(f"0x{crc:016x}\t{sym}\tvmlinux\tEXPORT_SYMBOL\n")
    print("wrote symvers.csv")


if __name__ == "__main__":
    main()
