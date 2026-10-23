#!/usr/bin/env bash
# One app-domain shot, foreground, with full-capture logcat.
#
# Why this shape:
#   * `adb logcat -v time > file` blocks until the device panics (adb exits with
#     a broken pipe).  Segmented `adb logcat -d` snapshots lost the tail every
#     time a panic rebooted the device -- that is what made a4/a6/a8/a10/a11 look
#     like "died at settle".
#   * The intent is fired from a subshell 5 s in, so the capture is already
#     running when the payload starts.
#   * Everything runs in the FOREGROUND of this call (no `&` escaping the tool),
#     per Steve's "no background commands" rule.
set -u
TAG=${1:-aX}
IDLE=${2:-20}
P=io.github.ghostlock.dace
W="$(cd "$(dirname "$0")" && pwd)"
LOG="$W/live-$TAG.log"

export MSYS_NO_PATHCONV=1

# --- wait for boot (a previous shot may have panicked) -----------------------
adb wait-for-device >/dev/null 2>&1
n=0
while [ $n -lt 40 ]; do
  B=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
  [ "$B" = "1" ] && break
  sleep 5; n=$((n+1))
done
echo "boot=$B"

# --- post-boot storm gate (hot.sh: firing inside it costs the first walk) ----
sleep "$IDLE"

# MIN_UPTIME: hold the shot until the machine has been up this many seconds.
#
# This is the controlled variable, and it has to be measured where the payload
# actually starts, not where the intent is sent: the payload runs its own
# [settle] gate for 90-180 s first, so the true firing uptime is
# intent_uptime + settle_duration.  Measured 2026-10-22, same binary, same env:
#   a15 settle 95s  -> fired ~201s -> route won, store did not land
#   a14 settle 96s  -> fired ~318s -> died on W1's first requeue
#   a13 settle 110s -> fired ~409s -> W1 LANDED, ran to W2b with a page HIT
# Monotonic, so "W1 is a coin flip" was the wrong model.
MIN_UPTIME=${MIN_UPTIME:-0}
if [ "$MIN_UPTIME" -gt 0 ]; then
  for _ in $(seq 1 120); do
    U=$(adb shell cat /proc/uptime 2>/dev/null | tr -d '\r' | awk '{print $1}')
    awk -v u="${U:-0}" -v m="$MIN_UPTIME" 'BEGIN{exit !(u>=m)}' && break
    echo "waiting: uptime=${U:-?} < $MIN_UPTIME"
    sleep 10
  done
fi

U=$(adb shell cat /proc/uptime 2>/dev/null | tr -d '\r' | awk '{print $1}')
E=$(adb shell 'cat /sys/fs/selinux/enforce' 2>/dev/null | tr -d '\r')
AFU=$(adb shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'" 2>/dev/null | tr -d '\r')
ENV=$(adb shell "run-as $P cat /data/user_de/0/$P/shared_prefs/ghostlock.jailbreak.xml" 2>/dev/null | tr -d '\r' | grep -o 'runner_env">[^<]*')
echo "uptime=$U enforce=$E runner_env=${ENV:-<none>}"
[ -n "$AFU" ] || { echo "ABORT: AFU still locked"; exit 3; }

# --- fire with the capture already running ----------------------------------
adb logcat -c
: > "$LOG"
# RUNNER_ENV: ';'-separated K=V overrides merged ON TOP of the recipe
# (Jailbreak.runnerEnv: recipe -> derived -> overrides).  RunActivity stores it
# in prefs, so this is the only way to A/B a knob without rebuilding the app.
RE_EXTRA=""
if [ -n "${RUNNER_ENV:-}" ]; then
  # single quotes so the DEVICE shell does not split on ';'
  RE_EXTRA="--es runner_env '$RUNNER_ENV'"
  echo "runner_env override: $RUNNER_ENV"
fi
( sleep 5; adb shell "am force-stop $P"; \
  adb shell "am start -n $P/.RunActivity --ez autorun true --es route app --ez dryrun false $RE_EXTRA" >/dev/null 2>&1 ) &
timeout "${CAPTURE_SECS:-460}" adb logcat -v time >> "$LOG" 2>&1
echo "capture ended (lines=$(wc -l < "$LOG"))"

# --- depth summary ----------------------------------------------------------
# The number that matters is the uptime at which the payload LEAVES settle,
# not when the intent was sent.  Derive it from the log.
T0=$(grep -aE "main=3 consumer=0" "$LOG" 2>/dev/null | head -1 | awk '{print $2}')
T1=$(grep -aE "\[T\+0ms\] exploit start" "$LOG" 2>/dev/null | head -1 | awk '{print $2}')
if [ -n "$T0" ] && [ -n "$T1" ]; then
  SETTLE=$("C:/Users/stevezmt/.workbuddy/binaries/python/versions/3.13.12/python.exe" -c "
import sys,datetime
f='%H:%M:%S.%f'
a=datetime.datetime.strptime('$T0',f); b=datetime.datetime.strptime('$T1',f)
print('%.1f' % (b-a).total_seconds())" 2>/dev/null)
  if [ -n "$SETTLE" ]; then
    echo "settle=${SETTLE}s  fired_uptime=$(awk -v u="${U:-0}" -v s="$SETTLE" 'BEGIN{printf "%.0f", u+s}')s"
  fi
fi
echo "--- depth ---"
for k in "cpu pair" "consumer FIRE" "mcast route won" "Write 1 complete" \
         "W2: cred" "W2: real_cred" "W3" "child is root" "exploit complete" \
         "magisk:s0" "handoff: ok=true"; do
  printf "%-22s %s\n" "$k" "$(grep -ac "$k" "$LOG" 2>/dev/null)"
done
echo "--- last payload lines ---"
grep -aE "google_poc_app|GhostLock" "$LOG" | sed 's/^\([0-9-]* [0-9:.]*\).*: /\1 /' | tail -6
echo "--- device ---"
adb shell cat /proc/uptime 2>/dev/null | tr -d '\r' | awk '{print "uptime="$1}'
