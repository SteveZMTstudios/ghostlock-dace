#!/usr/bin/env bash
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
PKG=io.github.ghostlock.dace
RES="E:/Users/Documents/Agent Workspace/security-audit/work/streak-corefix2.tsv"
ARC="E:/Users/Documents/Agent Workspace/security-audit/work/streak-corefix2-arc"
mkdir -p "$ARC"; : > "$RES"
for shot in 1 2 3; do
  echo "########## SHOT $shot ##########"
  OLD=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null|tr -d '\r')
  adb $SER reboot >/dev/null 2>&1
  for i in $(seq 1 40); do
    sleep 5
    B=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null|tr -d '\r')
    C=$(adb $SER shell getprop sys.boot_completed 2>/dev/null|tr -d '\r')
    if [ -n "$B" ] && [ "$B" != "$OLD" ] && [ "$C" = "1" ]; then echo "clean boot $B after $((i*5))s"; break; fi
  done
  for i in $(seq 1 12); do
    U=$(adb $SER shell "dumpsys user 2>/dev/null|grep -m1 'Unlock time'"|tr -d '\r')
    case "$U" in *[0-9]*) break;; esac
    adb $SER shell 'input keyevent 224' >/dev/null 2>&1; sleep 1
    adb $SER shell 'input keyevent 82'  >/dev/null 2>&1; sleep 1
    adb $SER shell 'input swipe 233 400 233 120 300' >/dev/null 2>&1; sleep 1
    adb $SER shell 'input text 8848' >/dev/null 2>&1; sleep 1
    adb $SER shell 'input keyevent 66' >/dev/null 2>&1; sleep 3
  done
  echo "unlock: $(adb $SER shell "dumpsys user 2>/dev/null|grep -m1 'Unlock time'"|tr -d '\r')"
  adb $SER shell "am force-stop $PKG" >/dev/null 2>&1
  adb $SER shell "rm -f /data/local/tmp/.ghostlock_native.log" >/dev/null 2>&1
  bash shizuku-start.sh >/dev/null 2>&1
  sleep 2
  BOOT=$(adb $SER shell cat /proc/sys/kernel/random/boot_id|tr -d '\r')
  adb $SER shell "am start -n $PKG/.RunActivity --ez autorun true --es route shizuku" >/dev/null 2>&1
  echo "fired $(date +%H:%M:%S) boot=$BOOT"
  RESULT="none"; ID=""
  for t in $(seq 1 44); do
    sleep 15
    ID=$(adb $SER shell 'su -c id 2>/dev/null'|tr -d '\r')
    if echo "$ID" | grep -q "u:r:magisk"; then RESULT="MAGISK"; break; fi
    B2=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null|tr -d '\r')
    if [ -n "$B2" ] && [ "$B2" != "$BOOT" ]; then RESULT="PANIC_REBOOT"; break; fi
    D=$(adb $SER shell 'grep -ac "exploit complete\|Write 1 failed\|Write 2 failed" /data/local/tmp/.ghostlock_native.log 2>/dev/null'|tr -d '\r')
    if [ "${D:-0}" != "0" ]; then RESULT="MISS_GRACEFUL"; break; fi
  done
  adb $SER shell 'cat /data/local/tmp/.ghostlock_native.log 2>/dev/null'|tr -d '\r' > "$ARC/shot$shot-native.log"
  W=$(grep -ac "mcast route won" "$ARC/shot$shot-native.log" 2>/dev/null)
  echo "shot=$shot result=$RESULT walks_won=$W id=$ID"
  printf '%s\t%s\t%s\twalks_won=%s\t%s\n' "$shot" "$BOOT" "$RESULT" "$W" "$ID" >> "$RES"
done
echo "=== STREAK RESULTS ==="
cat "$RES"
