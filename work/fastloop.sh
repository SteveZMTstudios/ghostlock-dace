#!/usr/bin/env bash
# Controlled FAST loop: fire the frozen config repeatedly, one ignition at a time,
# stop on the first run that completes the chain, on a device problem, or when the
# iteration budget runs out.  Every iteration appends its score line to
# work/fast-progress.log so the outcome is on disk even if this shell dies.
set -u
cd "$(dirname "$0")"
P=fast-progress.log
N="${1:-20}"
for i in $(seq 1 "$N"); do
  echo "=== iteration $i at $(date '+%H:%M:%S')" | tee -a "$P"
  if ! FAST=1 CONFIRM=yes bash bench.sh run recipe/dace-5.15.144.env scout/gl204 > /tmp/fl-$i.out 2>&1; then
    echo "!! bench returned non-zero (see /tmp/fl-$i.out) -- stopping" | tee -a "$P"; break
  fi
  line="$(grep -a 'score:' /tmp/fl-$i.out | tail -1)"
  echo "$line" | tee -a "$P"
  # success = the payload reported the chain finished and the handoff went in
  if grep -qa 'exploit complete' /tmp/fl-$i.out && grep -qaE 'KernelSU ready|magisk_ver|jailbroken' /tmp/fl-$i.out; then
    echo "*** CHAIN COMPLETE on iteration $i -- stopping and preserving evidence" | tee -a "$P"
    cp -r "$(ls -dt bench-2026-* | head -1)" "work/SUCCESS-$(date +%F_%H%M%S)" 2>/dev/null || true
    break
  fi
  if grep -qa 'REFUSING' /tmp/fl-$i.out; then echo "!! device guard refused -- stopping" | tee -a "$P"; break; fi
done
echo "=== loop done at $(date '+%H:%M:%S')" | tee -a "$P"
