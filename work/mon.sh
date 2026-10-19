#!/usr/bin/env bash
# mon.sh [minutes] -- watch a DEVICE-DRIVEN run and print its milestones.
#
# Reads the logcat stream the app writes (tag GhostLock) and the payload's own
# markers, and stops when the run reaches a terminal state or the device reboots
# (a panic).  It NEVER sends input: the operator drives the watch.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
MIN="${1:-20}"
NAME="${2:-sim}"
OUT="$NAME.logcat.txt"

sh_() { timeout 30 adb $SER shell "$1" 2>&1 | tr -d '\r'; }

BOOT0="$(sh_ 'cat /proc/sys/kernel/random/boot_id')"
echo "[mon] boot=$BOOT0  watching ${MIN}m ..."
timeout $((MIN*60)) adb $SER logcat -s GhostLock >"$OUT" 2>/dev/null &
WATCH=$!

last=""
t=0
while [ "$t" -lt $((MIN*60)) ]; do
  sleep 5; t=$((t+5))
  line="$(grep -aE 'doors open|root window open|handoff: ok|handoff: |payload exited|finished rc|skipping W3|FAULT|<s> exec|<s> env applied|staged ' "$OUT" 2>/dev/null | tail -1 | sed 's/.*GhostLock: //')"
  if [ -n "$line" ] && [ "$line" != "$last" ]; then last="$line"; echo "[+${t}s] $line"; fi
  case "$last" in
    *"finished rc="*|*"payload exited"*) echo "[mon] terminal state reached"; break ;;
  esac
  if [ $((t % 30)) -eq 0 ]; then
    b="$(sh_ 'cat /proc/sys/kernel/random/boot_id')"
    if [ -n "$b" ] && [ "$b" != "$BOOT0" ]; then
      echo "[mon] DEVICE REBOOTED ($BOOT0 -> $b) -- the kernel panicked during the run"
      break
    fi
  fi
done
kill $WATCH 2>/dev/null
echo "[mon] ---- outside verdict ----"
echo "magiskd : $(sh_ 'ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr "\n" "|"')"
echo "magisk -v: $(sh_ '/debug_ramdisk/magisk -v 2>&1')"
echo "su -c id : $(sh_ 'su -c "id" 2>&1 | head -1')"
echo "inodes   : $(sh_ 'stat -c "%n=%i" /debug_ramdisk/magisk /product/bin/magisk /product/bin/su 2>&1 | tr "\n" " "')"
echo "[mon] ---- last 25 app lines ----"
tail -25 "$OUT" | sed 's/.*GhostLock: //'
