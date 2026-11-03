#!/usr/bin/env bash
# Rebuild the reconstructed gl226 source and verify it against the real gl226.
#   usage: bash rebuild.sh [out.bin]
# Requires the NDK that work/build_runner.sh already uses.
set -e
export MSYS_NO_PATHCONV=1
HERE="$(cd "$(dirname "$0")" && pwd)"
CC="C:/Users/stevezmt/AppData/Local/Android/Sdk/ndk/28.2.13676358/toolchains/llvm/prebuilt/windows-x86_64/bin/aarch64-linux-android35-clang.cmd"
OUT_NAME="$(basename "${1:-build-gl226-reconstructed.bin}")"
cd "$HERE/src-gl226-reconstructed"
"$CC" -O2 -flto -Wall -Wno-unused-parameter -Wno-sign-compare -Wno-unused-function \
      -Isrc/core -Isrc/kernels -DTARGET_CONFIG_H='"target.h"' \
      -fPIE -pie -pthread -flto -static \
      src/core/main.c src/core/offsets_json.c src/core/util.c src/core/fops.c -o "$OUT_NAME"
mv -f "$OUT_NAME" "$HERE/$OUT_NAME"
cd "$HERE"
OUT="$OUT_NAME"
echo "[+] built: ./$OUT ($(stat -c %s "$OUT") bytes)"
echo "[*] 验收 1：行为指纹必须 0 缺失 / 0 多余"
strings -a "$OUT" | grep -aE "GHOSTLOCK_|^\[?(mcast|spray|settle|W1|W2|W3|witness|oracle)|doors open|payload creds" | sort -u > ".fp.tmp"
echo "    gl226 指纹 $(wc -l < STRINGS-behaviour.txt) 条 / 重建版 $(wc -l < ".fp.tmp") 条"
comm -23 STRINGS-behaviour.txt ".fp.tmp" | sed 's/^/    缺失: /'
comm -13 STRINGS-behaviour.txt ".fp.tmp" | sed 's/^/    多余: /'
rm -f ".fp.tmp"
echo "[*] 验收 2：我们的函数编译尺寸（gl226 是判据）"
readelf -sW gl226 | awk '$4=="FUNC"{print $3, $8}' | grep -E "^(3096|14536|1736|968|4684|1580|1060|624|10628|800|196|1616|664) " | sort -k2 > ".a.tmp"
readelf -sW "$OUT"        | awk '$4=="FUNC"{print $3, $8}' | grep -E "^(3096|14396|1736|972|4680|1580|1060|624|10552|800|196|1616|664) " | sort -k2 > ".b.tmp"
join -j 2 ".a.tmp" ".b.tmp" | awk '{printf "    %-30s gl226=%-6s 重建=%-6s %s\n", $1, $2, $3, ($2==$3?"OK":"DIFF")}'
rm -f ".a.tmp" ".b.tmp"
echo "[!] 不要用 sha256 相等当验收：工具链（bionic 版本）不同，见 DELTA.md §4"
