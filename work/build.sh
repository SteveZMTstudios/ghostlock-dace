#!/bin/bash
# Build the GhostLock dace port from src/core.  Mirrors the manual invocation
# used for gl_dace36..gl_dace42 (the Makefile is missing -static, so we drive
# clang directly).
#   usage: bash build.sh <outname>   e.g. bash build.sh gl_dace44
set -o pipefail
export MSYS_NO_PATHCONV=1

APP="E:/Users/Documents/Agent Workspace/security-audit/work/tools/ghostlock-app"
CC="C:/Users/stevezmt/AppData/Local/Android/Sdk/ndk/27.0.12077973/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android35-clang.cmd"
OUT="${1:-ghostlock_test}"

cd "$APP" || exit 1

CFLAGS="-O2 -flto -Wall -Wno-unused-parameter -Wno-sign-compare -Wno-unused-function -Isrc/core -Isrc/kernels -DTARGET_CONFIG_H=\"target.h\""
LDFLAGS="-fPIE -pie -pthread -flto -static"

"$CC" $CFLAGS $LDFLAGS \
  src/core/main.c src/core/offsets_json.c src/core/util.c src/core/fops.c \
  -o "$OUT"
rc=$?
echo "build rc=$rc"
if [ $rc -eq 0 ]; then
  ls -l "$OUT"
  sha256sum "$OUT"
fi
exit $rc
