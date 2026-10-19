#!/usr/bin/env bash
# usage: afu-shot-route.sh <route> <runner_env> <tag>
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"; PKG=io.github.ghostlock.dace
ROUTE="$1"; OVR="$2"; TAG="${3:-route}"
echo "== preflight =="
echo "boot=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null|tr -d '\r')  enforce=$(adb $SER shell cat /sys/fs/selinux/enforce 2>/dev/null|tr -d '\r')"
adb $SER shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'"|tr -d '\r'
for i in $(seq 1 12); do
  U=$(adb $SER shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'"|tr -d '\r')
  case "$U" in *[0-9]*) break;; esac
  adb $SER shell 'input keyevent 224' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input keyevent 82'  >/dev/null 2>&1; sleep 1
  adb $SER shell 'input swipe 233 400 233 120 300' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input text 8848' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input keyevent 66' >/dev/null 2>&1; sleep 3
done
adb $SER shell "am force-stop $PKG" >/dev/null 2>&1
adb $SER shell "rm -f /data/local/tmp/.ghostlock_native.log" >/dev/null 2>&1
bash shizuku-start.sh >/dev/null 2>&1; sleep 2
BOOT=$(adb $SER shell cat /proc/sys/kernel/random/boot_id|tr -d '\r')
ARGS="--ez autorun true --es route $ROUTE"
[ -n "$OVR" ] && ARGS="$ARGS --es runner_env '$OVR'"
adb $SER shell "logcat -c" >/dev/null 2>&1
adb $SER shell "am start -n $PKG/.RunActivity $ARGS" >/dev/null 2>&1
echo "fired $(date +%H:%M:%S) route=$ROUTE ovr=[$OVR] boot=$BOOT"
RES="timeout"
for t in $(seq 1 60); do
  sleep 10
  ID=$(adb $SER shell 'su -c id 2>/dev/null'|tr -d '\r')
  B2=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null|tr -d '\r')
  if echo "$ID" | grep -q "u:r:magisk"; then RES="MAGISK"; break; fi
  if [ -n "$B2" ] && [ "$B2" != "$BOOT" ]; then RES="PANIC_REBOOT"; break; fi
  D=$(adb $SER shell 'grep -ac "exploit complete\|Write 1 failed\|Write 2 failed\|finished rc=" /data/local/tmp/.ghostlock_native.log 2>/dev/null'|tr -d '\r')
  C=$(adb $SER shell 'logcat -d -s GhostLock 2>/dev/null | grep -c "finished rc="'|tr -d '\r')
  { [ "${D:-0}" != "0" ] || [ "${C:-0}" != "0" ]; } && { RES="STOPPED"; break; }
done
echo "result=$RES"
adb $SER shell 'cat /data/local/tmp/.ghostlock_native.log 2>/dev/null'|tr -d '\r' > "E:/Users/Documents/Agent Workspace/security-audit/work/rt-${TAG}.log"
adb $SER shell 'logcat -d -s GhostLock 2>/dev/null'|tr -d '\r' > "E:/Users/Documents/Agent Workspace/security-audit/work/rt-${TAG}-app.log"
echo "=== native(如有) 关键行 ==="
grep -aE "mode=|uid=|exec |route=|W1:|W2:|W3|selinux=|seccomp|done|failed" "E:/Users/Documents/Agent Workspace/security-audit/work/rt-${TAG}.log" 2>/dev/null | head -20
echo "=== app 侧 GL| 行 ==="
grep -a "GL|" "E:/Users/Documents/Agent Workspace/security-audit/work/rt-${TAG}-app.log" 2>/dev/null | tail -25
