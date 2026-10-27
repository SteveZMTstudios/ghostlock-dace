#!/usr/bin/env bash
# One clean shot, event-driven, exits the moment the outcome is known.
# usage: hot.sh [runner_env] [tag]
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
PKG=io.github.ghostlock.dace
OVR="$1"; TAG="${2:-hot}"
# POSTBOOT_WAIT: seconds to sit idle AFTER boot_completed before unlocking and
# firing.  Steve's hypothesis (2026-10-15): the watch's post-boot storm (deferred
# app starts, sync, services) can run for minutes, and firing inside it costs the
# first walk.  Default 0 = fire as soon as unlocked (the old behaviour).
POSTBOOT_WAIT="${POSTBOOT_WAIT:-180}"
W="E:/Users/Documents/Agent Workspace/security-audit/work"
LOG=/data/local/tmp/.ghostlock_native.log

say() { echo "[$(date +%H:%M:%S)] $*"; }

say "== install (this build must be the 20:45 one) =="
adb $SER install -r "$W/GhostLockApp/app/build/outputs/apk/debug/app-debug.apk" 2>&1 | tail -2
adb $SER shell "stat -c '%y' \$(pm path $PKG|sed 's/package://')" | tr -d '\r'

say "== clean boot =="
OLD=$(adb $SER shell cat /proc/sys/kernel/random/boot_id | tr -d '\r')
say "old boot=$OLD"
adb $SER reboot >/dev/null 2>&1
n=0
while [ $n -lt 60 ]; do
  sleep 5; n=$((n+1))
  B=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')
  C=$(adb $SER shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
  [ -n "$B" ] && [ "$B" != "$OLD" ] && [ "$C" = "1" ] && { say "booted $B (${n}0s)"; break; }
done
[ "$B" = "$OLD" ] && { say "FATAL: never rebooted"; exit 1; }

if [ "$POSTBOOT_WAIT" -gt 0 ]; then
  say "== sitting idle ${POSTBOOT_WAIT}s after boot (Steve's hypothesis) =="
  sleep "$POSTBOOT_WAIT"
  adb $SER shell "cat /proc/uptime" | tr -d '\r'
fi

say "== unlock (no PIN) =="
n=0
while [ $n -lt 10 ]; do
  U=$(adb $SER shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'" | tr -d '\r')
  case "$U" in *[0-9]*) say "AFU: $U"; break;; esac
  adb $SER shell 'input keyevent 224' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input swipe 233 400 233 120 300' >/dev/null 2>&1; sleep 2
  n=$((n+1))
done
echo "enforce=$(adb $SER shell cat /sys/fs/selinux/enforce 2>/dev/null | tr -d '\r')"

say "== transport =="
# !!! GRANT SHELL FOR SHIZUKU !!!
bash "$W/shizuku-start.sh" >/dev/null 2>&1; sleep 2
adb $SER shell 'ps -A -o PID,USER,NAME 2>/dev/null|grep -i shizuku_server' | tr -d '\r'

say "== fire (ovr=[$OVR]) =="
adb $SER shell "am force-stop $PKG" >/dev/null 2>&1
adb $SER shell "rm -f $LOG" >/dev/null 2>&1
BOOT=$(adb $SER shell cat /proc/sys/kernel/random/boot_id | tr -d '\r')
if [ -n "$OVR" ]; then
  adb $SER shell "am start -n $PKG/.RunActivity --ez autorun true --es route shizuku --es runner_env '$OVR'" >/dev/null 2>&1
else
  adb $SER shell "am start -n $PKG/.RunActivity --ez autorun true --es route shizuku" >/dev/null 2>&1
fi

RES=timeout
n=0
while [ $n -lt 80 ]; do
  sleep 5; n=$((n+1))
  ID=$(adb $SER shell 'su -c id 2>/dev/null' | tr -d '\r')
  if echo "$ID" | grep -q "u:r:magisk"; then RES=MAGISK; break; fi
  B2=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')
  if [ -n "$B2" ] && [ "$B2" != "$BOOT" ]; then RES=PANIC_REBOOT; break; fi
  T=$(adb $SER shell "grep -acE 'exploit complete|Write [12] failed|NO root channel reachable|finished rc=' $LOG 2>/dev/null" | tr -d '\r')
  if [ "${T:-0}" != "0" ]; then RES=TERMINAL; break; fi
done
say "RESULT=$RES after $((n*5))s id=[$ID]"
echo "enforce=$(adb $SER shell cat /sys/fs/selinux/enforce 2>/dev/null|tr -d '\r') magiskd=$(adb $SER shell 'ps -A 2>/dev/null|grep -c magiskd'|tr -d '\r')"

adb $SER shell "cat $LOG 2>/dev/null" | tr -d '\r' > "$W/rn-$TAG.log"
adb $SER shell 'logcat -d -s GhostLock 2>/dev/null' | tr -d '\r' > "$W/rn-$TAG-app.log"
echo "=== native: $(wc -l < "$W/rn-$TAG.log") lines ==="
grep -aE "mode=|W1:|W2|W3|route won|write LANDED|Write [12] failed|routed=|doors open|beacon|uid probe|settle\] firing|owner diag|lock override|task override" "$W/rn-$TAG.log" | tail -40
echo "=== tail ==="
tail -6 "$W/rn-$TAG.log"
