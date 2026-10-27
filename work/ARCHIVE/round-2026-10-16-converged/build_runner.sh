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
CC="C:/Users/stevezmt/AppData/Local/Android/Sdk/ndk/28.2.13676358/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android35-clang.cmd"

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
# The source tree under tools/ghostlock-app is shared and drifts between runs;
# rebuilding from it silently produced a runner 80 KB smaller than the one that
# demonstrably flipped selinux_state.enforcing (gl_dace44, sha 6fda9675...).
# Shipping the verified artefact removes that whole failure mode. Pass
# --rebuild to compile from source again (and re-verify before trusting it).
# ---------------------------------------------------------------------------
PROVEN="E:/Users/Documents/Agent Workspace/security-audit/work/tools/ghostlock-app/gl_dace44"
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
