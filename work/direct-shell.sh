#!/usr/bin/env bash
# Direct SHELL-domain shot of the single runner (uid 2000, u:r:shell:s0).
#   usage: direct-shell.sh <tag> [runner]
# No app, no Shizuku: adb shell execs the payload itself.  Steve authorised this
# for feasibility checks (2026-10-22) -- stitch back into the app afterwards.
export MSYS_NO_PATHCONV=1
set -u
SER="-s C101X36101815"
W="E:/Users/Documents/Agent Workspace/security-audit/work"
TAG="${1:?usage: direct-shell.sh <tag> [runner]}"
RUNNER="${2:-$W/gl234}"
D=/data/local/tmp/gls

adb $SER shell "mkdir -p $D /data/local/tmp/jailbreak" >/dev/null 2>&1
adb $SER push "$RUNNER" $D/libghostlock64.so >/dev/null 2>&1
adb $SER shell "chmod 755 $D/libghostlock64.so" >/dev/null 2>&1
echo "[info] $(adb $SER shell "ls -l $D/libghostlock64.so" | tr -d '\r')"
echo "[info] uptime=$(adb $SER shell 'cat /proc/uptime' | tr -d '\r' | awk '{print $1}') enforce=$(adb $SER shell 'cat /sys/fs/selinux/enforce' 2>/dev/null | tr -d '\r')"

adb $SER shell "cd $D && GHOSTLOCK_HOME=/data/local/tmp \
GHOSTLOCK_STATUS_FILE=/data/local/tmp/jailbreak/status \
GHOSTLOCK_PAYLOAD_LOG=/data/local/tmp/jailbreak/payload.log \
GHOSTLOCK_CORE=3 GHOSTLOCK_TASK_LEAK=1 \
$D/libghostlock64.so" > "$W/rn-$TAG.log" 2>&1
echo "[info] rc=$? lines=$(wc -l < "$W/rn-$TAG.log")"
tail -20 "$W/rn-$TAG.log"
