#!/usr/bin/env bash
# THE single build entry for the dace payload.  Deterministic by construction:
#   baseline = work/GL226-PROVENANCE/src-gl226-reconstructed/  (READ-ONLY, never edit)
#   deltas    = work/PATCHES/*.patch                           (the only place edits live)
#   toolchain = NDK 27.0.12077973, the one build_gl.log records for gl226
#
# Why this file exists (2026-10-20 09:20): three source trees had drifted
# independently -- baseline, build-fix27, build-fix272 -- and the one I compiled
# last had silently lost patch 0001, so shot c9 ran `core 3 not active; remapping
# main -> 0` on a build that was supposed to have fixed exactly that.  A patch
# set that only exists as edits inside throwaway copies is not a patch set.
#
#   usage: bash build_payload.sh <out-name>       e.g. bash build_payload.sh gl230
set -euo pipefail
export MSYS_NO_PATHCONV=1

OUT="${1:?usage: build_payload.sh <out-name>}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
PROV="$ROOT/GL226-PROVENANCE/src-gl226-reconstructed"
PATCHES="$ROOT/PATCHES"

# gl226's own toolchain.  build_gl.log:
#   === build_gl.sh 2026-10-10T00:46:19+08:00 -> gl226
#   --- CC: .../ndk/27.0.12077973/.../aarch64-linux-android35-clang.cmd
# The same source under 28.2.13676358 lands ~82 KB smaller than gl226 and cannot
# be compared with it at all.
NDK_VER="${NDK_VER:-27.0.12077973}"
CC="C:/Users/stevezmt/AppData/Local/Android/Sdk/ndk/$NDK_VER/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android35-clang.cmd"
[ -f "$CC" ] || CC="$CC.exe"
[ -f "$CC" ] || { echo "FATAL: NDK $NDK_VER missing. gl226 was built with 27.0.12077973." >&2; exit 1; }

# The provenance tree must be pristine before we start.
( cd "$ROOT/GL226-PROVENANCE" && sha256sum -c SHA256SUMS.txt >/dev/null ) \
  || { echo "FATAL: GL226-PROVENANCE is modified. It is read-only -- restore it first." >&2; exit 1; }

# WORKDIR=<path> to reuse an existing tree instead of .build-$OUT.  Needed when
# the derived tree already exists: `rm -rf` on it trips the agent's bulk-delete
# guard, and this script must stay the only build entry point.
# A fresh, never-reused derived tree.  The old `rm -rf .build-$OUT` tripped the
# agent's bulk-delete guard on rebuilds, and reusing the tree would double-apply
# the patches -- so the directory name carries a nonce and nothing is ever
# deleted by this script.  Old .build-* trees are the caller's to clean up.
WORK="$ROOT/.build-$OUT-$$"
mkdir -p "$WORK"
cp -r "$PROV/src" "$WORK/src"

echo "== applying patches (baseline = GL226-PROVENANCE, read-only)"
for p in "$PATCHES"/*.patch; do
  [ -e "$p" ] || { echo "   (none)"; break; }
  ( cd "$WORK" && patch -p1 --silent < "$p" ) \
    || { echo "FATAL: patch did not apply: $p" >&2; exit 1; }
  echo "   + $(basename "$p")"
done

echo "== verifying every patch is actually present"
fail=0
grep -q "requested core %d parked" "$WORK/src/core/main.c" || { echo "   MISSING: patch 0001 (wake before remap)" >&2; fail=1; }
grep -q "ghostlock_survive"    "$WORK/src/core/util.c" || { echo "   MISSING: patch 0002 (crash-survivable log)" >&2; fail=1; }
# 0003 is the one that matters: the recorded live root ran with the forged
# lock taken from the LEAKED mm_struct, not from the reclaimed page.  Without
# it we are back on round150's ~20% reclaim wall and every miss crashes in
# rt_mutex_adjust_prio_chain on mm_struct bytes (measured c9, x27=page+0xE80).
grep -q "lock override: fake_lock=%016zx (= %s + 0x330)" "$WORK/src/core/util.c" \
  || { echo "   MISSING: patch 0003 (lock from leaked mm)" >&2; fail=1; }
grep -q "task override: fake_task=%016zx" "$WORK/src/core/util.c" \
  || { echo "   MISSING: patch 0003 (task from owner pool)" >&2; fail=1; }
grep -q "measured-good: 2/3 landed" "$WORK/src/core/main.c" \
  || { echo "   MISSING: patch 0004 (force main core 3)" >&2; fail=1; }
# 0030: the Magisk handoff must be DISPATCHED from the payload, not left to the
# root script (that script's channel check runs before the file channel exists,
# so the 2026-10-25 20:36 run reported "handoff pending" with no `su` at all).
grep -q "magisk_handoff_watch" "$WORK/src/core/main.c" \
  || { echo "   MISSING: patch 0030 (magisk handoff from the payload)" >&2; fail=1; }
[ "$fail" = 0 ] || exit 1
echo "   all present"

echo "== building with NDK $NDK_VER"
cd "$WORK"
"$CC" -O2 -flto -Wall -Wno-unused-parameter -Wno-sign-compare -Wno-unused-function \
      -Isrc/core -Isrc/kernels -DTARGET_CONFIG_H='"target.h"' \
      -fPIE -pie -pthread -flto -static \
      src/core/main.c src/core/offsets_json.c src/core/util.c src/core/fops.c -o "$OUT"

cp -f "$OUT" "$ROOT/$OUT"
cd "$ROOT"
echo "[+] $ROOT/$OUT  ($(stat -c %s "$OUT") bytes)"

# ---- acceptance against the real gl226 -------------------------------------
# NOT sha256: the six source hashes in build_gl.log match the reconstruction only
# for offsets_json.c, so gl226 was built from a tree with uncommitted edits.  The
# criterion is the behaviour fingerprint list plus per-function compiled sizes.
echo "[*] acceptance 1: behaviour fingerprints"
ext() { perl -0777 -ne 'while(/([\x20-\x7e]{6,})/g){print "$1\n"}' "$1" 2>/dev/null \
        | grep -aE "GHOSTLOCK_|^\[?(mcast|spray|settle|W1|W2|W3|witness|oracle)|doors open|payload creds" \
        | sort -u; }
ext "$ROOT/$OUT" > "$ROOT/.fp.new"
ext "$ROOT/GL226-PROVENANCE/gl226" > "$ROOT/.fp.ref"
echo "    gl226 $(wc -l < "$ROOT/.fp.ref") / built $(wc -l < "$ROOT/.fp.new")"
miss=$(comm -23 "$ROOT/.fp.ref" "$ROOT/.fp.new" | wc -l)
extra=$(comm -13 "$ROOT/.fp.ref" "$ROOT/.fp.new" | wc -l)
echo "    missing=$miss extra=$extra"
comm -23 "$ROOT/.fp.ref" "$ROOT/.fp.new" | sed 's/^/      MISSING: /' | head -10
comm -13 "$ROOT/.fp.ref" "$ROOT/.fp.new" | sed 's/^/      EXTRA:   /' | head -10
[ "$miss" = 0 ] && [ "$extra" = 0 ] || echo "    !! fingerprint mismatch"

echo "[*] acceptance 2: per-function sizes vs gl226"
readelf -sW "$ROOT/GL226-PROVENANCE/gl226" 2>/dev/null | awk '$4=="FUNC"{print $3,$8}' | sort -k2 > "$ROOT/.a.ref"
readelf -sW "$ROOT/$OUT"                   2>/dev/null | awk '$4=="FUNC"{print $3,$8}' | sort -k2 > "$ROOT/.a.new"
join -j2 "$ROOT/.a.ref" "$ROOT/.a.new" | awk '{if($2==$3)ok++; else d++} END{printf "    byte-identical %d / differing %d\n", ok, d}'
join -j2 "$ROOT/.a.ref" "$ROOT/.a.new" | awk '$2!=$3{printf "      %-30s gl226=%-7s built=%-7s %+d\n",$1,$2,$3,$3-$2}'
rm -f "$ROOT/.fp.new" "$ROOT/.fp.ref" "$ROOT/.a.ref" "$ROOT/.a.new"
echo "[*] sources kept in $WORK for inspection"
