#!/usr/bin/env bash
# Autonomous batch: fire the SAME configuration up to MAX times, one clean boot
# per shot (hot.sh does it), stop on TWO CONSECUTIVE losses -- the project's own
# acceptance rule ("1 负继续，2 负停手回滚，不许开第三发").
#
# usage: batch.sh <runner_env|-> <tag> [max]
#   batch.sh GHOSTLOCK_OWNER_POOL=0 pool0 3
#   batch.sh - baseline 3
export MSYS_NO_PATHCONV=1
W="E:/Users/Documents/Agent Workspace/security-audit/work"
OVR="$1"; TAG="$2"; MAX="${3:-3}"
SUM="$W/batch-$TAG.summary"
: > "$SUM"

echo "== batch $TAG  ovr=[$OVR]  max=$MAX  start $(date +%H:%M:%S)" | tee -a "$SUM"

streak=0; wins=0; losses=0
for i in $(seq 1 "$MAX"); do
  tag="$TAG-$i"
  if [ "$OVR" = "-" ]; then
    bash "$W/hot.sh" "$tag" > "$W/hot-$tag.out" 2>&1
  else
    bash "$W/hot.sh" "$OVR" "$tag" > "$W/hot-$tag.out" 2>&1
  fi
  line=$(grep -a "RESULT=" "$W/hot-$tag.out" | tail -1 | sed 's/^\[[0-9:]*\] *//')
  id=$(grep -ao "id=\[[^]]*\]" "$W/hot-$tag.out" | tail -1)
  # The acceptance criterion is the device's own answer, not the log's claim.
  ok=0
  echo "$id" | grep -q "uid=0(root)" && echo "$id" | grep -q "magisk:s0" && ok=1
  # fall back to a live probe if hot.sh never printed one
  if [ "$ok" = 0 ]; then
    live=$(adb -s C101X36101815 shell "su -c id" 2>/dev/null | tr -d '\r')
    echo "$live" | grep -q "uid=0(root)" && echo "$live" | grep -q "magisk:s0" && ok=1
  fi
  if [ "$ok" = 1 ]; then
    wins=$((wins+1)); streak=0
    echo "[$i] WIN   $line $id" | tee -a "$SUM"
  else
    losses=$((losses+1)); streak=$((streak+1))
    crash=$(grep -a "pc :" "$W/hot-$tag.out" | tail -1 | cut -c1-70)
    echo "[$i] LOSS  $line $id  ${crash:-}" | tee -a "$SUM"
  fi
  # The discriminator worth carrying between shots.
  att=$(grep -ao "attempts=[0-9]*" "$W/hot-$tag.out" | tail -1)
  wit=$(grep -ac "REFUSING to ignite" "$W/hot-$tag.out" 2>/dev/null)
  echo "     attempts=${att:-?} witness_refusals=${wit:-0}" | tee -a "$SUM"
  if [ "$streak" -ge 2 ]; then
    echo "== two consecutive losses -- STOPPING this variant (rule)" | tee -a "$SUM"
    break
  fi
done
echo "== batch $TAG done $(date +%H:%M:%S): wins=$wins losses=$losses" | tee -a "$SUM"
