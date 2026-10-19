#!/usr/bin/env bash
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
PKG=io.github.ghostlock.dace
echo "== preflight =="
echo "boot=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null|tr -d '\r')"
adb $SER shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'"|tr -d '\r'
echo "enforce=$(adb $SER shell cat /sys/fs/selinux/enforce 2>/dev/null|tr -d '\r')"
# unlock to AFU
for i in $(seq 1 12); do
  U=$(adb $SER shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'"|tr -d '\r')
  case "$U" in *[0-9]*) echo "[AFU] $U"; break;; esac
  adb $SER shell 'input keyevent 224' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input keyevent 82' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input swipe 233 400 233 120 300' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input text 8848' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input keyevent 66' >/dev/null 2>&1; sleep 3
done
echo "== reset =="
adb $SER shell "am force-stop $PKG" >/dev/null 2>&1
adb $SER shell "rm -f /data/local/tmp/.ghostlock_native.log" >/dev/null 2>&1
bash shizuku-start.sh >/dev/null 2>&1
sleep 2
adb $SER shell 'ps -A -o PID,USER,NAME 2>/dev/null|grep -i shizuku_server'|tr -d '\r'
echo "== fire (default config + mcast_stamp_task=init_task) =="
adb $SER shell "logcat -c" >/dev/null 2>&1
adb $SER shell "am start -n $PKG/.RunActivity --ez autorun true --es route shizuku" >/dev/null 2>&1
echo "launched $(date +%H:%M:%S)"
for t in $(seq 1 48); do
  sleep 15
  R=$(adb $SER shell 'grep -a "second shot (fresh page) routed=" /data/local/tmp/.ghostlock_native.log 2>/dev/null | tail -1'|tr -d '\r')
  M=$(adb $SER shell 'ps -A 2>/dev/null | grep -c magiskd'|tr -d '\r')
  echo "  t=$((t*15))s magiskd=${M:-NA}  $R"
  [ -n "$R" ] && break
  [ "${M:-0}" != "0" ] && break
done
echo "== walk enters (task must be SLIDE_INIT_TASK) =="
adb $SER shell 'grep -a "mcast route enter walk#" /data/local/tmp/.ghostlock_native.log 2>/dev/null'|tr -d '\r'
echo "== won / result =="
adb $SER shell 'grep -aE "mcast route won|second shot|ORACLE|doors open|real_cred store verified" /data/local/tmp/.ghostlock_native.log 2>/dev/null | tail -12'|tr -d '\r'
echo "== tail =="
adb $SER shell 'tail -10 /data/local/tmp/.ghostlock_native.log 2>/dev/null'|tr -d '\r'
echo "== magiskd =="
adb $SER shell 'ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd'|tr -d '\r'
adb $SER shell '/debug_ramdisk/magisk -v 2>/dev/null'|tr -d '\r'
adb $SER shell 'su -c id 2>/dev/null'|tr -d '\r'
