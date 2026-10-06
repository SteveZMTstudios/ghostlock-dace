#!/bin/bash
# Cold-boot determinism sweep for W1.
# Each trial starts from a fresh boot (SELinux Enforcing) and records whether
# ./gl_dace42 --w1-only lands the write (permissive) or panics.
#   usage: bash w1_cold_sweep.sh <trials> [bin]
set -o pipefail
export MSYS_NO_PATHCONV=1

WORK="E:/Users/Documents/Agent Workspace/security-audit/work"
cd "$WORK" || exit 1

N="${1:-4}"
BIN="${2:-gl_dace42}"
OUT="w1_cold_sweep.txt"
: > "$OUT"

say() { echo "$*" | tee -a "$OUT"; }

wait_boot() {
  adb wait-for-device >/dev/null 2>&1
  for k in $(seq 1 90); do
    bc=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
    [ "$bc" = "1" ] && return 0
    sleep 2
  done
  return 1
}

for i in $(seq 1 "$N"); do
  say "===== trial $i  $(date +%H:%M:%S) ====="
  wait_boot
  enf0=$(adb shell getenforce 2>/dev/null | tr -d '\r')
  up0=$(adb shell cat /proc/uptime 2>/dev/null | tr -d '\r')
  say "pre : enforce=$enf0 uptime=$up0"

  timeout 150 adb shell "cd /data/local/tmp && ./$BIN --w1-only" > "w1_cold_$i.log" 2>&1
  rc=$?
  say "run : rc=$rc"

  sleep 6
  wait_boot
  enf1=$(adb shell getenforce 2>/dev/null | tr -d '\r')
  up1=$(adb shell cat /proc/uptime 2>/dev/null | tr -d '\r')
  br=$(adb shell getprop ro.boot.bootreason 2>/dev/null | tr -d '\r')
  say "post: enforce=$enf1 uptime=$up1 bootreason=$br"
  grep -a "mcast route won\|mcast route done\|SELinux permissive\|SELinux stayed\|attempt [0-9]*/15\|setattr done" \
       "w1_cold_$i.log" | tail -4 | sed 's/^/  | /' | tee -a "$OUT"

  if grep -qa "SELinux stayed permissive" "w1_cold_$i.log"; then
    say "result: SUCCESS (permissive, no panic)"
  else
    say "result: NO-LAND (panic or short-circuit)"
  fi

  if [ "$i" -lt "$N" ]; then
    say "-- reboot -> cold state for next trial --"
    adb reboot >/dev/null 2>&1
    sleep 10
    wait_boot
  fi
done
say "===== sweep done  $(date +%H:%M:%S) ====="
