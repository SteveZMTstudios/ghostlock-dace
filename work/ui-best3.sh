#!/usr/bin/env bash
# Three UI rounds, one clean boot per round, with a RELIABLE tap.
#
# Why the tap needs help: the watch's AutoResume moves the app to the background
# ~60 s after launch (logcat: "AutoResume: Moving task ... isVisible=false"), so
# a blind `input tap` lands on whatever is on screen.  And after a successful run
# the button no longer runs the jailbreak at all -- it reads "打开 Magisk"
# (MainActivity.kt:712, gated on a LIVE RootProbe), so a tap on a rooted device
# just opens the manager.
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"
PKG=io.github.ghostlock.dace
W="E:/Users/Documents/Agent Workspace/security-audit/work"
LOG=/data/local/tmp/.ghostlock_native.log
ROUNDS="${ROUNDS:-3}"
OUT="$W/ui-best3.txt"
: > "$OUT"

foreground_ok() {
  adb $SER shell "dumpsys window 2>/dev/null | grep -q 'mFocusedApp=.*$PKG/.MainActivity'"
}

ensure_foreground() {
  local t
  for t in 1 2 3 4 5; do
    adb $SER shell "am start -n $PKG/.MainActivity" >/dev/null 2>&1
    sleep 2
    foreground_ok && return 0
  done
  return 1
}

tap_and_verify() {
  local t
  for t in 1 2 3 4 5; do
    ensure_foreground || { echo "  tap: app never came to the foreground" >> "$OUT"; return 1; }
    adb $SER shell "input tap 155 361" >/dev/null 2>&1
    sleep 8
    # `pgrep -f libghostlock64` MATCHES THE SHELL THAT RAN IT (its own cmdline
    # contains the pattern) -- that is how round 1 reported "payload started at
    # +13s" while no log file and no payload existed.  Use the log file: the app
    # truncates it per run, so its appearance is a signal nothing else can fake.
    if adb $SER shell "test -f $LOG" 2>/dev/null; then return 0; fi
    if [ "$(adb $SER shell "ps -A -o NAME= | grep -c '^libghostlock64'" 2>/dev/null | tr -d '\r ')" != "0" ]; then return 0; fi
    echo "  tap attempt $t: no payload started; last app log:" >> "$OUT"
    adb $SER shell "logcat -d -v time -t 120 2>/dev/null" 2>/dev/null | tr -d '\r' \
      | grep -ai "ghostlock" | tail -3 | cut -c1-150 >> "$OUT"
  done
  return 1
}

round() {
  local i="$1" t0 b0 el
  adb $SER reboot >/dev/null 2>&1
  local n=0
  while [ $n -lt 90 ]; do
    sleep 3; n=$((n+3))
    [ "$(adb $SER shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break
  done
  bash "$W/shizuku-start.sh" >/dev/null 2>&1
  b0=$(adb $SER shell cat /proc/sys/kernel/random/boot_id | tr -d '\r')
  # The log lives on /data and SURVIVES the reboot: "exploit complete" from the
  # previous round is still in it.  Delete it after the boot, before the tap.
  adb $SER shell "rm -f $LOG" >/dev/null 2>&1
  echo "=== round $i  boot_id=$b0" >> "$OUT"

  t0=$(date +%s)
  if ! tap_and_verify; then
    echo "  RESULT: the tap never started a run" >> "$OUT"
    adb $SER pull $LOG "$W/rn-ui-round$i.log" >/dev/null 2>&1
    echo "  log      : work/rn-ui-round$i.log" >> "$OUT"
    return
  fi
  echo "  payload started at +$(( $(date +%s) - t0 ))s" >> "$OUT"

  local done_=0 rebooted=0
  for n in $(seq 1 80); do
    sleep 5
    el=$(( $(date +%s) - t0 ))
    local b1
    b1=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')
    if [ -n "$b1" ] && [ "$b1" != "$b0" ]; then rebooted=1; break; fi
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
    echo "  witness  : HIT=$(adb $SER shell "grep -ac 'witness.*HIT' $LOG" 2>/dev/null | tr -d '\r') MISS=$(adb $SER shell "grep -ac 'witness.*MISS' $LOG" 2>/dev/null | tr -d '\r')" >> "$OUT"
  else
    echo "  RESULT: started but no verdict within ${el}s" >> "$OUT"
    adb $SER shell "tail -3 $LOG" 2>/dev/null | tr -d '\r' >> "$OUT"
  fi
  adb $SER pull $LOG "$W/rn-ui-round$i.log" >/dev/null 2>&1
  echo "  log      : work/rn-ui-round$i.log" >> "$OUT"
}

for i in $(seq 1 "$ROUNDS"); do round "$i"; done
echo "=== done $(date +%H:%M:%S)" >> "$OUT"
