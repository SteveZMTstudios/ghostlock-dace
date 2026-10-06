#!/usr/bin/env bash
# Pinned build command line for the GhostLock dace runner.
#   usage: ./build_gl.sh <out-name>          e.g. ./build_gl.sh gl_dace70
# Fixes the exact NDK/clang, flags, include paths and target config so every
# binary is reproducible.  Recorded SHA256 of the sources goes to build_gl.log.
set -euo pipefail
OUT="${1:?usage: build_gl.sh <out-name>}"
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/tools/ghostlock-app"
NDK="${NDK:-C:/Users/stevezmt/AppData/Local/Android/Sdk/ndk/27.0.12077973}"
CC="$NDK/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android35-clang.cmd"
[ -f "$CC" ] || CC="${CC}.exe"
cd "$APP"
{
  echo "=== build_gl.sh $(date -Iseconds) -> $OUT"
  echo "--- CC: $CC"
  echo "--- source hashes:"
  sha256sum src/core/main.c src/core/util.c src/core/fops.c src/core/offsets_json.c \
            src/core/target.h src/core/common.h \
            ../../kernels/5.15.144-android13-8-gc8ae98590581-ab151/offsets.h 2>/dev/null || true
} >> "$ROOT/build_gl.log"
"$CC" -O2 -flto -Wall -Wno-unused-parameter -Wno-sign-compare -Wno-unused-function \
  -Isrc/core -Isrc/kernels -DTARGET_CONFIG_H=\"target.h\" \
  -fPIE -pie -pthread -flto -static \
  src/core/main.c src/core/offsets_json.c src/core/util.c src/core/fops.c -o "$OUT"
sha256sum "$OUT" | tee -a "$ROOT/build_gl.log"
ls -la "$OUT"
