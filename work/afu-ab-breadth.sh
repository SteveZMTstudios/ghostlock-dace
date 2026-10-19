#!/usr/bin/env bash
# afu-ab-breadth.sh [N_PER_ARM] -- bounded INTERLEAVED AFU A/B on the breadth-vs-drain question for
# W1's reclaim, the one the round141 DIAG proved is REACHABILITY (free is correct; the target is one
# entry among a thousand, freed LAST into a tail-append buddy list).
#
# common.h says it outright: "the binding constraint at AFU is breadth, not the head of the list ...
# the reclaim used to queue only 416 frags -- it could never exhaust the pool and reach a target that
# was not already the very next one popped.  Each pair still queues ~26 skbs, so 64 pairs is ~1664
# frag pages == ~26 MB held; select with GHOSTLOCK_PAIRS."  The recipe ships GHOSTLOCK_PAIRS=48.
#
# Arms (interleaved; all + SYNTH_CRED + sc0 = no W2 second shot, settle 3000/20000):
#   pre0     : GHOSTLOCK_PRESTEAL=0                      PAIRS=48   (control = today's recipe)
#   p64      : GHOSTLOCK_PRESTEAL=0                      PAIRS=64   (breadth only)
#   holdp64  : GHOSTLOCK_PRESTEAL=1 HOLD=1 PRESTEAL_PAIRS=40  PAIRS=64   (drain + breadth)
#
# Read each run's own `[spray] reclaim:` and `order-2 pool: held` lines -- the held/pairs values are
# printed by the payload, so the arm in force is auditable from the run, not from the driver.
# Safety: /data + /cache only; root-owned stray = RESULT (exit 8, stop, never reboot it).
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-2}"
BIN="${BIN:-glsc}"
B='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000'
PRE0="$B;GHOSTLOCK_PRESTEAL=0;GHOSTLOCK_PAIRS=48"
P64="$B;GHOSTLOCK_PRESTEAL=0;GHOSTLOCK_PAIRS=64"
HP64="$B;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=40;GHOSTLOCK_PAIRS=64"
OUT="abbreadth-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
echo "BIN=$BIN N_per_arm=$N OUT=$OUT" | tee "$OUT/run.txt"
stop=0
for i in $(seq 1 "$N"); do
  for arm in pre0 p64 holdp64; do
    [ "$stop" = 1 ] && break
    case "$arm" in pre0) EK="$PRE0" ;; p64) EK="$P64" ;; holdp64) EK="$HP64" ;; esac
    echo "=== attempt arm=$arm rep=$i ===" | tee -a "$OUT/run.txt"
    EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=300 bash afu-shot-sc0.sh sc0 2>&1 | tr -d '\r' \
      | tee "$OUT/$arm-$i.log" | grep -E "^\[(verdict|keep|stray|out)\]" | tee -a "$OUT/run.txt"
    v="$(grep -m1 '\[verdict\]' "$OUT/$arm-$i.log")"
    d="$(grep -m1 '^\[out\]' "$OUT/$arm-$i.log" | awk '{print $2}')"
    if [ -n "$d" ] && [ -f "$d/gl.log" ]; then
      echo "  --- reclaim / walks ---" | tee -a "$OUT/run.txt"
      grep -aE "order-2 pool: held|\[spray\] reclaim:|=== W1|=== W2|walk#. |route won|doors open" \
        "$d/gl.log" | head -14 | tee -a "$OUT/run.txt"
    fi
    case "$v" in *DOORS-OPEN*|*keep*|*exit\ 8*) echo "  *** stopping: $v" | tee -a "$OUT/run.txt"; stop=1 ;; esac
  done
done
echo "--- tally ---" | tee -a "$OUT/run.txt"
for a in pre0 p64 holdp64; do grep -aE '^\[verdict\]' "$OUT"/$a-*.log 2>/dev/null | sed "s/^/$a /" | tee -a "$OUT/run.txt"; done
echo "OUT=$OUT"
