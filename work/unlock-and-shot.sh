#!/usr/bin/env bash
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
for i in $(seq 1 12); do
  U=$(adb $SER shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'"|tr -d '\r')
  case "$U" in *[0-9]*) echo "[AFU] $U"; break;; esac
  adb $SER shell 'input keyevent 224' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input keyevent 82' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input swipe 233 400 233 120 300' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input text 8848' >/dev/null 2>&1; sleep 1
  adb $SER shell 'input keyevent 66' >/dev/null 2>&1; sleep 3
done
exec bash afu-upstream-model-shot.sh
