#!/usr/bin/env bash
# One clean shot of the UPSTREAM native in the SHELL domain (uid 2000, u:r:shell:s0)
# -- same binary, same profile as the app-domain run: only the DOMAIN differs.
# usage: hot-upstream-shell.sh [profile-on-device] [tag]
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
W="E:/Users/Documents/Agent Workspace/security-audit/work"
PROF="${1:-/data/local/tmp/dace-glk1.bin}"
TAG="${2:-us1}"

adb $SER shell "mkdir -p /data/local/tmp/up" >/dev/null 2>&1
adb $SER push "$W/GhostLockApp/app/src/main/jniLibs/arm64-v8a/libglup64.so" /data/local/tmp/up/libglup64.so >/dev/null
adb $SER push "$W/GhostLockApp/app/src/main/jniLibs/arm64-v8a/libglup64.so" /data/local/tmp/up/libghostlock64.so >/dev/null
adb $SER push "$PROF" /data/local/tmp/up/profile.bin >/dev/null
adb $SER shell "chmod 755 /data/local/tmp/up/*" >/dev/null 2>&1

echo "[$(date +%H:%M:%S)] == boot state =="
adb $SER shell 'cat /proc/sys/kernel/random/boot_id; getenforce; cat /proc/uptime'

echo "[$(date +%H:%M:%S)] == fire upstream native (shell domain) =="
adb $SER shell "GHOSTLOCK_HOME=/data/local/tmp/up /data/local/tmp/up/libglup64.so --load-prebuilt-profile /data/local/tmp/up/profile.bin" > "$W/rn-$TAG.log" 2>&1
echo "[$(date +%H:%M:%S)] == rc=$? =="
adb $SER shell 'cat /proc/sys/kernel/random/boot_id; getenforce'
grep -avE "debug.execution" "$W/rn-$TAG.log" | tail -25
