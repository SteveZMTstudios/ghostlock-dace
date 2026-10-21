#!/usr/bin/env bash
# One clean shot of the UPSTREAM native (libglup64.so) in the APP domain.
# usage: hot-upstream.sh [runner_env] [tag]
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
PKG=io.github.ghostlock.dace
OVR="$1"; TAG="${2:-up1}"
W="E:/Users/Documents/Agent Workspace/security-audit/work"
LOG=/data/local/tmp/.ghostlock_native.log
say() { echo "[$(date +%H:%M:%S)] $*"; }

say "== install =="
adb $SER install -r "$W/GhostLockApp/app/build/outputs/apk/debug/app-debug.apk" 2>&1 | tail -1

say "== clean boot =="
OLD=$(adb $SER shell cat /proc/sys/kernel/random/boot_id | tr -d '\r')
adb $SER reboot >/dev/null 2>&1
n=0; B=""
while [ $n -lt 60 ]; do
  sleep 5; n=$((n+1))
  B=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')
  C=$(adb $SER shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
  [ -n "$B" ] && [ "$B" != "$OLD" ] && [ "$C" = "1" ] && break
done
[ "$B" = "$OLD" ] && { say "FATAL: never rebooted"; exit 1; }

say "== unlock =="
n=0
while [ $n -lt 10 ]; do
  U=$(adb $SER shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'" | tr -d '\r')
  case "$U" in *[0-9]*) break;; esac
  adb $SER shell 'input keyevent 224' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input swipe 233 400 233 120 300' >/dev/null 2>&1; sleep 2
  n=$((n+1))
done
echo "enforce=$(adb $SER shell cat /sys/fs/selinux/enforce 2>/dev/null | tr -d '\r')"

say "== select upstream native (SP use_upstream=1) =="
adb $SER shell "am start -n io.github.ghostlock.dace/.MainActivity --ez use_upstream true" >/dev/null 2>&1
sleep 4
adb $SER shell "run-as $PKG ls -la /data/user_de/0/$PKG/files/ 2>/dev/null" | tr -d '\r'

say "== fire (APP domain, upstream native) =="
adb $SER shell "am force-stop $PKG" >/dev/null 2>&1
adb $SER shell "rm -f $LOG" >/dev/null 2>&1
BOOT=$(adb $SER shell cat /proc/sys/kernel/random/boot_id | tr -d '\r')
if [ -n "$OVR" ]; then
  adb $SER shell "am start -n $PKG/.RunActivity --ez autorun true --es route app --es runner_env '$OVR'" >/dev/null 2>&1
else
  adb $SER shell "am start -n $PKG/.RunActivity --ez autorun true --es route app" >/dev/null 2>&1
fi

RES=timeout
n=0; ID=""
: > "$W/rn-$TAG-app.log"
while [ $n -lt 80 ]; do
  sleep 5; n=$((n+1))
  adb $SER shell 'logcat -d -s GhostLock 2>/dev/null' | tr -d '\r' >> "$W/rn-$TAG-app.log"
  ID=$(adb $SER shell 'su -c id 2>/dev/null' | tr -d '\r')
  if echo "$ID" | grep -q "u:r:magisk"; then RES=MAGISK; break; fi
  B2=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')
  if [ -n "$B2" ] && [ "$B2" != "$BOOT" ]; then RES=PANIC_REBOOT; break; fi
  T=$(adb $SER shell "grep -acE 'exploit complete|Write [12] failed|NO root channel reachable|finished rc=' $LOG 2>/dev/null" | tr -d '\r')
  if [ "${T:-0}" != "0" ]; then RES=TERMINAL; break; fi
done
say "RESULT=$RES after $((n*5))s id=[$ID]"
echo "enforce=$(adb $SER shell cat /sys/fs/selinux/enforce 2>/dev/null|tr -d '\r') magiskd=$(adb $SER shell 'ps -A 2>/dev/null|grep -c magiskd'|tr -d '\r')"
adb $SER shell "run-as $PKG cat /data/user_de/0/$PKG/files/jailbreak/payload.log 2>/dev/null" | tr -d '\r' > "$W/rn-$TAG.log"
echo "=== upstream stdout lines: $(wc -l < "$W/rn-$TAG.log")"
tail -25 "$W/rn-$TAG.log"
