#!/usr/bin/env bash
# Three clean-boot rounds over the Shizuku (shell-domain) route, 2-of-3 acceptance.
# Stops after the second loss -- a third shot on the same systematic error is a
# lottery, not a test.
#   usage: shizuku-3.sh <tagprefix>
export MSYS_NO_PATHCONV=1
set -u
P=io.github.ghostlock.dace
PFX="${1:?usage: shizuku-3.sh <tagprefix>}"
W="E:/Users/Documents/Agent Workspace/security-audit/work"
WIN=0
LOSE=0

port_ready() {
  n=0
  while [ $n -lt 24 ]; do
    sleep 5; n=$((n+1))
    B=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
    [ "$B" = "1" ] && return 0
  done
  return 1
}

for i in 1 2 3; do
  R="$PFX$i"
  echo "===== round $R ====="
  adb reboot >/dev/null 2>&1
  sleep 40
  if ! port_ready; then echo "[$R] device never reached boot_completed -- aborting"; break; fi
  sleep 12
  bash "$W/shizuku-start.sh" >/dev/null 2>&1
  bash "$W/run-round.sh" "$R" shizuku >/dev/null 2>&1

  if grep -aq "handoff: ok=true" "$W/live-$R.log" 2>/dev/null; then
    WIN=$((WIN+1)); echo "[$R] WIN  (handoff ok)"
    grep -a "su -c id -> rc=0" "$W/live-$R.log" | tail -1
  else
    LOSE=$((LOSE+1)); echo "[$R] LOSS (tail below)"
    grep -aE "Write 1 complete|W2: cred attempt|REFUSING|MISS\(|DEVICE DOWN" "$W/live-$R.log" | tail -4
  fi
  echo "score: $WIN win / $LOSE lose"
  [ $LOSE -ge 2 ] && { echo "== two losses: stopping (systematic error, not a lottery) =="; break; }
  [ $WIN -ge 2 ] && { echo "== 2 of 3 reached =="; break; }
done
echo "FINAL: $WIN / 3 (losses $LOSE)"
