#!/usr/bin/env python3
"""Dump everything about a .ko that a hand-built replacement has to reproduce.

Sections (name, type, flags, align, entsize), the symbol table, and the
relocations -- plus where __this_module stores name/init/exit, which is read
out of .rela.gnu.linkonce.this_module rather than guessed from struct module.
"""
import sys

SHT = {0: "NULL", 1: "PROGBITS", 2: "SYMTAB", 3: "STRTAB", 4: "RELA",
       8: "NOBITS", 9: "REL"}
FLAG = [(0x1, "W"), (0x2, "A"), (0x4, "X"), (0x10, "M"), (0x20, "S"),
        (0x40, "I"), (0x80, "L"), (0x400, "T")]


def flags(v):
    return "".join(c for bit, c in FLAG if v & bit) or "-"


def read(path):
    with open(path, "rb") as f:
        d = f.read()
    shoff = int.from_bytes(d[0x28:0x30], "little")
    shentsize = int.from_bytes(d[0x3A:0x3C], "little")
    shnum = int.from_bytes(d[0x3C:0x3E], "little")
    shstrndx = int.from_bytes(d[0x3E:0x40], "little")
    raw = []
    for i in range(shnum):
        o = shoff + i * shentsize
        raw.append(dict(zip(
            ("name", "type", "flags", "addr", "off", "size", "link", "info",
             "align", "entsize"),
            (int.from_bytes(d[o:o + 4], "little"),
             int.from_bytes(d[o + 4:o + 8], "little"),
             int.from_bytes(d[o + 8:o + 16], "little"),
             int.from_bytes(d[o + 16:o + 24], "little"),
             int.from_bytes(d[o + 24:o + 32], "little"),
             int.from_bytes(d[o + 32:o + 40], "little"),
             int.from_bytes(d[o + 40:o + 44], "little"),
             int.from_bytes(d[o + 44:o + 48], "little"),
             int.from_bytes(d[o + 48:o + 56], "little"),
             int.from_bytes(d[o + 56:o + 64], "little")))))
    strtab = raw[shstrndx]["off"]
    for s in raw:
        e = d.index(b"\0", strtab + s["name"])
        s["sname"] = d[strtab + s["name"]:e].decode("utf-8", "replace")
        s["data"] = d[s["off"]:s["off"] + s["size"]]
    return d, raw


def main():
    path = sys.argv[1]
    d, secs = read(path)
    print(f"== {path}  {len(d)} bytes, {len(secs)} sections")
    print(f"{'idx':>3} {'name':32s} {'type':9s} {'fl':4s} {'align':>5s} {'size':>7s} {'entsz':>5s}")
    for i, s in enumerate(secs):
        print(f"{i:3d} {s['sname'][:32]:32s} {str(SHT.get(s['type'], s['type'])):9s} "
              f"{flags(s['flags']):4s} {s['align']:5d} {s['size']:7d} {s['entsize']:5d}")

    for i, s in enumerate(secs):
        if s["type"] != 2:
            continue
        strsec = secs[s["link"]]["data"]
        print(f"\n-- symtab {s['sname']} ({s['size'] // 24} entries)")
        for k in range(s["size"] // 24):
            o = k * 24
            nm, info, other, shndx, val, sz = (
                int.from_bytes(s["data"][o:o + 4], "little"),
                s["data"][o + 4], s["data"][o + 5],
                int.from_bytes(s["data"][o + 6:o + 8], "little"),
                int.from_bytes(s["data"][o + 8:o + 16], "little"),
                int.from_bytes(s["data"][o + 16:o + 24], "little"))
            e = strsec.index(b"\0", nm)
            name = strsec[nm:e].decode("utf-8", "replace")
            bind = info >> 4
            typ = info & 0xF
            print(f"   [{k:2d}] {name[:30]:30s} bind={bind} type={typ} "
                  f"shndx={shndx} value={val:#x} size={sz}")

    for i, s in enumerate(secs):
        if s["type"] != 4:
            continue
        target = secs[s["info"]]["sname"] if s["info"] < len(secs) else "?"
        print(f"\n-- rela {s['sname']} -> {target} ({s['size'] // 24} entries)")
        for k in range(s["size"] // 24):
            o = k * 24
            off = int.from_bytes(s["data"][o:o + 8], "little")
            info = int.from_bytes(s["data"][o + 8:o + 16], "little")
            add = int.from_bytes(s["data"][o + 16:o + 24], "little", signed=True)
            print(f"   off={off:#06x} sym={info >> 32} type={info & 0xffffffff} "
                  f"addend={add}")

    tm = next((s for s in secs if s["sname"].startswith(".gnu.linkonce.this_module")), None)
    if tm:
        print(f"\n-- __this_module  {tm['size']} bytes, first 64:")
        for o in range(0, min(64, len(tm["data"])), 16):
            print(f"   +{o:03x}  {tm['data'][o:o + 16].hex(' ')}")


if __name__ == "__main__":
    main()
