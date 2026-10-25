#!/usr/bin/env bash
# Three UI rounds, one clean boot per round.  A successful run parks a payload
# that never exits, and the app then refuses every later tap ("a Shizuku run is
# already in flight") until the device reboots -- so a 3-round demo is only
# possible as 3 separate boots.
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
PKG=io.github.ghostlock.dace
W="E:/Users/Documents/Agent Workspace/security-audit/work"
LOG=/data/local/tmp/.ghostlock_native.log
ROUNDS="${ROUNDS:-3}"
OUT="$W/ui-best3.txt"
: > "$OUT"

round() {
  local i="$1" t0 b0
  adb $SER reboot >/dev/null 2>&1
  local n=0
  while [ $n -lt 90 ]; do
    sleep 3; n=$((n+3))
    [ "$(adb $SER shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break
  done
  bash "$W/shizuku-start.sh" >/dev/null 2>&1
  b0=$(adb $SER shell cat /proc/sys/kernel/random/boot_id | tr -d '\r')
  # The log lives on /data and SURVIVES the reboot, so "exploit complete" from
  # the previous round is still in it.  Delete it after the boot, before the
  # tap -- otherwise the first poll matches stale content and the script
  # reboots the device in the middle of a live run.
  adb $SER shell "rm -f $LOG" >/dev/null 2>&1
  adb $SER shell "am start -n $PKG/.MainActivity" >/dev/null 2>&1
  sleep 4
  t0=$(date +%s)
  adb $SER shell "input tap 155 361" >/dev/null 2>&1
  echo "=== round $i  boot_id=$b0  tap=$(date +%H:%M:%S)" >> "$OUT"

  local done_=0 rebooted=0 started=0 el=0
  for n in $(seq 1 80); do
    sleep 5
    el=$(( $(date +%s) - t0 ))
    local b1
    b1=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')
    if [ -n "$b1" ] && [ "$b1" != "$b0" ]; then rebooted=1; break; fi
    if [ "$started" = "0" ] && adb $SER shell "grep -aq 'exploit start' $LOG" 2>/dev/null; then
      started=1; echo "  exploit started at +${el}s" >> "$OUT"
    fi
    if adb $SER shell "grep -aq 'exploit complete' $LOG" 2>/dev/null; then done_=1; break; fi
  done

  if [ "$rebooted" = "1" ]; then
    echo "  RESULT: device rebooted on its own (PANIC) after ${el}s" >> "$OUT"
    adb $SER shell "cat /sys/fs/pstore/dmesg-ramoops-0" 2>/dev/null \
      | grep -a "pc :\|Comm:\|Kernel panic" | head -3 >> "$OUT"
  elif [ "$done_" = "1" ]; then
    echo "  RESULT: exploit complete after ${el}s" >> "$OUT"
    echo "  su -c id : $(adb $SER shell 'su -c id' 2>/dev/null | tr -d '\r')" >> "$OUT"
    echo "  magiskd  : $(adb $SER shell 'ps -A | grep -c magiskd' 2>/dev/null | tr -d '\r')" >> "$OUT"
    echo "  boot RO  : $(adb $SER shell 'su -c blockdev --getro /dev/block/by-name/boot' 2>/dev/null | tr -d '\r')" >> "$OUT"
  elif [ "$started" = "0" ]; then
    echo "  RESULT: the tap never started a run (button state? shizuku?) after ${el}s" >> "$OUT"
    adb $SER shell "ps -A | grep -c libghostlock" 2>/dev/null | tr -d '\r' >> "$OUT"
  else
    echo "  RESULT: started but no verdict within ${el}s" >> "$OUT"
    adb $SER shell "tail -3 $LOG" 2>/dev/null | tr -d '\r' >> "$OUT"
  fi
  adb $SER pull $LOG "$W/rn-ui-round$i.log" >/dev/null 2>&1
  echo "  log      : work/rn-ui-round$i.log" >> "$OUT"
}

for i in $(seq 1 "$ROUNDS"); do round "$i"; done
echo "=== done $(date +%H:%M:%S)" >> "$OUT"
