#!/usr/bin/env bash
# Assemble the module body and transplant it into dfr0.ko's dead ost_write region.
set -euo pipefail
NDK=${NDK:-/c/Users/stevezmt/AppData/Local/Android/Sdk/ndk/28.2.13676358/toolchains/llvm/prebuilt/windows-x86_64/bin}
HERE=$(cd "$(dirname "$0")" && pwd)
BASE=${BASE:-0x10c}          # .text offset of the dead function we take over
HOLE=${HOLE:-348}            # its size in bytes (0x15c)

"$NDK/clang.exe" --target=aarch64-linux-android30 -c "$HERE/dfmod.S" -o "$HERE/dfmod.o"
"$NDK/llvm-objcopy.exe" -O binary --only-section=.text "$HERE/dfmod.o" "$HERE/dfmod.bin"
SIZE=$(wc -c <"$HERE/dfmod.bin")
LIT=$("$NDK/llvm-nm.exe" "$HERE/dfmod.o" | awk '$3=="lit_printk"{print $1}')
echo "blob: $SIZE bytes (hole $HOLE), lit_printk at blob+0x$LIT"
[ "$(printf %d "$SIZE")" -le "$(printf %d "$HOLE")" ] || { echo "FAIL: blob does not fit"; exit 1; }

python - "$HERE" "$BASE" "$SIZE" "$LIT" <<'PY'
import sys, os, struct
here, base, size, lit = sys.argv[1], int(sys.argv[2],16), int(sys.argv[3]), int(sys.argv[4],16)
ko = os.path.join(here, 'dfr0.ko')
d = bytearray(open(ko,'rb').read())
shoff = struct.unpack_from('<Q', d, 0x28)[0]
es, en, si = struct.unpack_from('<HHH', d, 0x3A)
secs = [struct.unpack_from('<IIQQQQIIQQ', d, shoff+i*es) for i in range(en)]
base_sh = secs[si][4]
def nm(n):
    e = d.index(b'\0', base_sh+n); return d[base_sh+n:e].decode()
text = next(v for v in secs if v[1]==1 and v[2]&4)
blob = open(os.path.join(here,'dfmod.bin'),'rb').read()

# 1. the body
d[text[4]+base : text[4]+base+size] = blob
# 2. init_module at 0xe0 becomes a branch to it
struct.pack_into('<I', d, text[4]+0xe0, 0x14000000 | (((base-0xe0)>>2) & 0x03FFFFFF))
# 3. the _printk literal moves into the new body
lit_off = base + lit
repointed = 0
killed = []
for v in secs:
    if v[1]==4 and v[7]==3:
        for k in range(v[5]//24):
            o = v[4]+k*24
            off, info, add = struct.unpack_from('<QQq', d, o)
            typ = info & 0xFFFFFFFF
            if typ == 257 and repointed == 0:
                struct.pack_into('<Q', d, o, lit_off)     # r_offset -> our literal
                repointed += 1
            elif base <= off < base+size:
                struct.pack_into('<Q', d, o+8, (info>>32)<<32)   # R_AARCH64_NONE
                killed.append(hex(off))
open(ko,'wb').write(bytes(d))
print(f"patched: body at {base:#x} ({size} B), b at 0xe0, literal -> {lit_off:#x}, neutralised {killed}")
assert repointed == 1, "did not repoint the ABS64 literal relocation"
PY
