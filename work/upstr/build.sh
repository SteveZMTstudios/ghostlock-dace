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
NDK_ROOT="$NDK" "$MAKE" ghostlock API="$API"
cp -f "$UP/build/native/ghostlock" "$ROOT/ghostlock-upstream"
ls -l "$ROOT/ghostlock-upstream"
