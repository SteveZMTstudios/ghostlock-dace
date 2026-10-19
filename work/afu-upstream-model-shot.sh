#!/usr/bin/env bash
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
PKG=io.github.ghostlock.dace
OVR='GHOSTLOCK_LOCK_MM=;GHOSTLOCK_FAKE_OWNER=1'

echo "== preflight =="
echo "boot=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null|tr -d '\r')"
adb $SER shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'"|tr -d '\r'
echo "enforce=$(adb $SER shell cat /sys/fs/selinux/enforce 2>/dev/null|tr -d '\r')"

echo "== reset =="
adb $SER shell "am force-stop $PKG" >/dev/null 2>&1
adb $SER shell "rm -f /data/local/tmp/.ghostlock_native.log" >/dev/null 2>&1
bash shizuku-start.sh >/dev/null 2>&1
sleep 2
adb $SER shell 'ps -A -o PID,USER,NAME 2>/dev/null|grep -i shizuku_server'|tr -d '\r'

echo "== fire (upstream model: LOCK_MM off, FAKE_OWNER on) =="
adb $SER shell "logcat -c" >/dev/null 2>&1
adb $SER shell "am start -n $PKG/.RunActivity --ez autorun true --es route shizuku --es runner_env 'GHOSTLOCK_LOCK_MM=;GHOSTLOCK_FAKE_OWNER=1'" >/dev/null 2>&1
echo "launched $(date +%H:%M:%S)"
sleep 3
echo "-- override echo in logcat --"
adb $SER shell 'logcat -d -s GhostLock 2>/dev/null | grep -i "runner_env\|override" | tail -3'|tr -d '\r'

for t in $(seq 1 44); do
  sleep 15
  W=$(adb $SER shell 'grep -ac "mcast route enter walk#3" /data/local/tmp/.ghostlock_native.log 2>/dev/null'|tr -d '\r')
  R=$(adb $SER shell 'grep -a "second shot (fresh page) routed=" /data/local/tmp/.ghostlock_native.log 2>/dev/null | tail -1'|tr -d '\r')
  echo "  t=$((t*15))s walk3=${W:-NA}  $R"
  [ -n "$R" ] && break
done
echo "== walk#3 enter line (task must be PAGE task now) =="
adb $SER shell 'grep -a "mcast route enter walk#3" /data/local/tmp/.ghostlock_native.log 2>/dev/null | tail -1'|tr -d '\r'
echo "== route slot line =="
adb $SER shell 'grep -a "route slot=" /data/local/tmp/.ghostlock_native.log 2>/dev/null | tail -4'|tr -d '\r'
echo "== tail =="
adb $SER shell 'tail -16 /data/local/tmp/.ghostlock_native.log 2>/dev/null'|tr -d '\r'
echo "== magisk? =="
adb $SER shell 'ps -A 2>/dev/null | grep -c magiskd'|tr -d '\r'
