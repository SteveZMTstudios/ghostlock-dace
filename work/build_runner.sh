#!/bin/bash
# Build the 64-bit GhostLock runner and drop it where Gradle will package it.
#
# WHY THIS EXISTS
#   dace's Android userspace is 32-bit only:
#       ro.zygote=zygote32   ro.product.cpu.abilist=armeabi-v7a,armeabi
#   but the kernel is arm64, so 64-bit ELFs do run (that is how gl_dace42 works
#   from adb shell).  The PoC manipulates 64-bit kernel virtual addresses and
#   its stack geometry was measured for the 64-bit syscall entry path, so it
#   must NOT be recompiled as 32-bit.
#
#   => the APK ships this as a "library" (libghostlock64.so) purely so the
#      package manager extracts it, and the 32-bit JNI shim execs it.
#      Geometry stays byte-identical to the proven standalone build.
set -o pipefail
export MSYS_NO_PATHCONV=1

APP="E:/Users/Documents/Agent Workspace/security-audit/work/tools/ghostlock-app"
PROJ="E:/Users/Documents/Agent Workspace/security-audit/work/GhostLockApp"
# NDK 27.0.12077973 is the toolchain gl226 was actually built with -- work/build_gl.log
# line for the 2026-10-10T00:46:19 -> gl226 build records
#   --- CC: .../ndk/27.0.12077973/.../aarch64-linux-android35-clang.cmd
# This is not cosmetic.  The same source under 28.2.13676358 lands ~82 KB smaller than
# gl226 (2401440 vs 2483440); under 27.0.12077973 it lands 144 bytes LARGER, with 170/170
# behaviour fingerprints and 1732 byte-identical function sizes against the real gl226.
# Everything built here between 2026-10-10 and 2026-10-20 used 28.2 and every one of
# those shots failed.  Before changing this line, read the `-- CC:` line in build_gl.log.
CC_NDK_VER="${CC_NDK_VER:-27.0.12077973}"
CC="C:/Users/stevezmt/AppData/Local/Android/Sdk/ndk/$CC_NDK_VER/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android35-clang.cmd"
[ -f "$CC" ] || CC="$CC.exe"
[ -f "$CC" ] || { echo "FATAL: NDK $CC_NDK_VER not found. The gl226 toolchain is 27.0.12077973 -- do not silently fall back to another one." >&2; exit 1; }

cd "$APP" || exit 1

# Deliberately built WITHOUT -DANDROID_APP_NO_LKM: the runner stays a plain
# printf-to-stdout static PIE, byte-for-byte the same shape as the proven
# standalone gl_dace42. The 32-bit JNI shim captures its stdout through a pipe
# and forwards it to logcat, so we lose no diagnostics.
# (No liblog here: -static needs liblog.a and the NDK only ships liblog.so.)
CFLAGS="-O2 -flto -Wall -Wno-unused-parameter -Wno-sign-compare -Wno-unused-function
        -Isrc/core -Isrc/kernels -DTARGET_CONFIG_H=\"target.h\""
LDFLAGS="-fPIE -pie -pthread -flto -static"

mkdir -p "$PROJ/app/src/main/cpp/runner"

# ---------------------------------------------------------------------------
# PROVEN mode (default): ship the binary that was actually verified on-device.
#
# 2026-10-20: this pointed at gl_dace44 (2026-09-28), which has landed nothing
# since.  The only artefact with landing records is gl226 (2026-10-10, built from
# 62374ed): h2, h3 and c3b each produced `consumer FIRE` + `mcast route done=1`
# + `enforce=0` with it.  Nothing built since has landed once in 8 shots.
#
# 62374ed already reads the whole stamp surface from the ENVIRONMENT --
# GHOSTLOCK_MCAST_OFF / _SHAPE / _STAMP / _TRIPLE_OFF / _RESTAMP, GHOSTLOCK_CORE,
# GHOSTLOCK_MCAST_ATTEMPTS, GHOSTLOCK_FLUSH, GHOSTLOCK_PRESTEAL -- so every
# experiment is a knob ON gl226 and a rebuild is never required.  It is also not
# reproducible: a clean rebuild of 62374ed comes out 2401440 bytes against
# gl226's 2483440, so "same source" does not mean "same binary" here.
# ---------------------------------------------------------------------------
PROVEN="E:/Users/Documents/Agent Workspace/security-audit/work/tools/ghostlock-app/gl226"
if [ "$1" != "--rebuild" ] && [ -f "$PROVEN" ]; then
  echo "[*] PROVEN mode: shipping verified binary $PROVEN"
  sha256sum "$PROVEN"
  for abi in arm64-v8a armeabi-v7a; do
    mkdir -p "$PROJ/app/src/main/jniLibs/$abi"
    cp "$PROVEN" "$PROJ/app/src/main/jniLibs/$abi/libghostlock64.so"
  done
  ls -l "$PROJ/app/src/main/jniLibs/arm64-v8a/libghostlock64.so"
  echo "[+] proven runner installed into jniLibs/{arm64-v8a,armeabi-v7a}"
  exit 0
fi

echo "[*] building 64-bit runner from source (--rebuild)..."
"$CC" $CFLAGS $LDFLAGS \
  src/core/main.c src/core/offsets_json.c src/core/util.c src/core/fops.c \
  -o "$PROJ/app/src/main/cpp/runner/libghostlock64.so"
rc=$?
[ $rc -ne 0 ] && { echo "build rc=$rc"; exit $rc; }

for abi in arm64-v8a armeabi-v7a; do
  mkdir -p "$PROJ/app/src/main/jniLibs/$abi"
  cp "$PROJ/app/src/main/cpp/runner/libghostlock64.so" "$PROJ/app/src/main/jniLibs/$abi/libghostlock64.so"
done

ls -l "$PROJ/app/src/main/jniLibs/arm64-v8a/libghostlock64.so"
file "$PROJ/app/src/main/jniLibs/arm64-v8a/libghostlock64.so" 2>/dev/null || true
echo "[+] runner installed into jniLibs/{arm64-v8a,armeabi-v7a}"
