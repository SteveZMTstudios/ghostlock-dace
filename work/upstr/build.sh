#!/usr/bin/env bash
# 纯上游 payload 的独立构建：一行都不改 upstream-ghostlock/。
# 上游自带 Makefile（make -C src ghostlock），Gradle 也只是调用它。
# 这里只做三件事：钉死 NDK 版本、钉死 API、把产物拷到本目录。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
UP="$ROOT/../upstream-ghostlock"
NDK="${NDK:-/c/Users/stevezmt/AppData/Local/Android/Sdk/ndk/29.0.13113456}"
API="${API:-35}"
MAKE="${MAKE:-mingw32-make}"

[ -d "$UP/src" ] || { echo "FATAL: $UP/src 不存在" >&2; exit 1; }
[ -x "$NDK/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android$API-clang++"$'\x2ecmd' ] \
  || [ -f "$NDK/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android$API-clang++.cmd" ] \
  || { echo "FATAL: NDK $NDK 没有 API $API 的 clang wrapper" >&2; exit 1; }

cd "$UP/src"
# 必须静态链接：dace 的**用户空间是 32 位**，盘上没有 /system/bin/linker64，
# 动态链接的 aarch64 可执行文件会以 "No such file or directory" 失败（找不到解释器）。
# 上游默认 LDFLAGS 是 `-fPIE -pie ... -static-libstdc++`，那仍然依赖 libc.so + linker64。
LDFLAGS_OVERRIDE="-pthread -flto -static"
rm -f "$UP/build/native/ghostlock"
NDK_ROOT="$NDK" "$MAKE" ghostlock API="$API" LDFLAGS="$LDFLAGS_OVERRIDE"
cp -f "$UP/build/native/ghostlock" "$ROOT/ghostlock-upstream"
ls -l "$ROOT/ghostlock-upstream"
