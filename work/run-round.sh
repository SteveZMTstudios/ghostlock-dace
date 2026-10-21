#!/usr/bin/env bash
# One round with a streaming log.
#   usage: run-round.sh <tag> [route]      route = shizuku (default) | app
# adb only installs/triggers and reads the app's own output -- it never executes
# the payload.  SHELL-DOMAIN BYPASS TEST when route=shizuku.
export MSYS_NO_PATHCONV=1
set -u
P=io.github.ghostlock.dace
TAG="${1:?usage: run-round.sh <tag> [shizuku|app]}"
ROUTE="${2:-shizuku}"
W="E:/Users/Documents/Agent Workspace/security-audit/work"
LOG="$W/live-$TAG.log"
: > "$LOG"

adb logcat -c
( adb logcat -v time; echo "--- logcat ended ---" ) >> "$LOG" 2>&1 &
LT=$!
( adb shell "run-as $P tail -F -n 0 /data/user_de/0/$P/files/jailbreak/payload.log";
  echo "--- tail ended ---" ) >> "$LOG" 2>&1 &
TT=$!
sleep 3

adb shell am force-stop "$P" >> "$LOG" 2>&1
adb shell am start -n "$P/.RunActivity" --ez autorun true --es route "$ROUTE" --ez dryrun false >> "$LOG" 2>&1

for i in $(seq 1 60); do
  sleep 2
  U=$(adb shell cat /proc/uptime 2>/dev/null | awk '{print $1}')
  B=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
  if [ -z "${U:-}" ]; then
    echo "[$((i*2))s] DEVICE DOWN" | tee -a "$LOG"
    break
  fi
  echo "[$((i*2))s] boot=$B uptime=$U" >> "$LOG"
done
kill $LT $TT 2>/dev/null
echo "=== $TAG ($ROUTE) done ==="
