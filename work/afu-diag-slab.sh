#!/usr/bin/env bash
# afu-diag-slab.sh [N] -- N AFU attempts of the shell route with the SYNTH-CRED payload and
# GHOSTLOCK_DIAG=2, then report the payload's OWN slab oracle for each run.
#
# Question this answers (single, decisive): when W1's walk misses, is it because
#   (a) the target mm_struct slab was NEVER DISCARDED (the free did not put 4 pages on an
#       order-2 free list at all -- a free-side bug / wrong object), or
#   (b) the slab WAS discarded and the frag reclaim still did not take it (a reach/migratetype
#       problem -- the balloon/movreclaim family)?
# `GHOSTLOCK_DIAG=2` turns on mm_slab_probe() before and after the target free; the payload prints
#   [slab] target window: mm A->B (delta) slabs C->D (delta) act ... -> target slab discarded
#                                                                    or "TARGET SLAB NEVER FREED".
# It also prints the F0/F5/F6 diag_snap draws and the root-only kpageflags witness.
#
# NOTE: DIAG=2 inserts /proc reads into the reclaim window (that is exactly why it is gated), so it
# perturbs the very thing it measures -- it is a DIAGNOSTIC run, not a delivery run. Its value is
# the free-side verdict, which the reads do not fabricate.
#
# Uses afu-shot-sc0.sh (the `sc0` arm: SYNTH_CRED + no W2 second shot) -- the §4 round141 loss class
# is removed so the diagnostic is not polluted by it.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-2}"
BIN="${BIN:-glsc}"
EK='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_DIAG=2;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000'
OUT="diagslab-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
echo "BIN=$BIN N=$N OUT=$OUT" | tee "$OUT/run.txt"
for i in $(seq 1 "$N"); do
  echo "=== attempt $i/$N ===" | tee -a "$OUT/run.txt"
  EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=300 bash afu-shot-sc0.sh sc0 2>&1 | tr -d '\r' \
    | tee "$OUT/attempt-$i.log" | grep -E '^\[(verdict|keep|stray|out)\]' | tee -a "$OUT/run.txt"
  d="$(grep -m1 '^\[out\]' "$OUT/attempt-$i.log" | awk '{print $2}')"
  if [ -n "$d" ] && [ -f "$d/gl.log" ]; then
    echo "  --- slab oracle ---" | tee -a "$OUT/run.txt"
    grep -aE "\[slab\]|TARGET SLAB NEVER FREED|target slab discarded" "$d/gl.log" | tail -6 | tee -a "$OUT/run.txt"
    echo "  --- walk/witness ---" | tee -a "$OUT/run.txt"
    grep -aE "=== W1|=== W2|walk#[0-9]|route won|witness\[|doors open|value=" "$d/gl.log" | head -20 | tee -a "$OUT/run.txt"
  fi
  v="$(grep -m1 '\[verdict\]' "$OUT/attempt-$i.log")"
  case "$v" in *DOORS-OPEN*|*keep*|*exit\ 8*) echo "  *** stopping on: $v" | tee -a "$OUT/run.txt"; break ;; esac
done
echo "OUT=$OUT"
