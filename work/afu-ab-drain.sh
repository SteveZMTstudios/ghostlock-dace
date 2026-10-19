#!/usr/bin/env bash
# afu-ab-drain.sh [N_PER_ARM] -- AFU A/B isolating the DRAIN SIZE under PRESTEAL_HOLD=1.
#
# Hypothesis (from util.c ~2740-2765): the default PRESTEAL (HOLD=0) releases ~1040 order-2 blocks
# ONE INSTRUCTION BEFORE the target free, so 1040 blocks sit BETWEEN the reclaim and its target ->
# the target is at the TAIL and the frag sweep must exhaust everything ahead of it. PRESTEAL_HOLD=1
# keeps the pool OUT of the allocator through the whole window, so the target free lands near the
# HEAD of the order-2 list and the next frag pops it. BIGGER held pool => shorter list ahead of the
# target => closer to the head.
#
# PRESTEAL_HOLD=1 has only ever been run with PRESTEAL_PAIRS=40 (never 80/160: the 10-06 80/160 test
# predates/omits HOLD). So "HOLD=1 + a much bigger drain" is genuinely untested.
#
# Arms (BOTH HOLD=1; only the drain size varies):
#   hold40  : PRESTEAL=1 HOLD=1 PRESTEAL_PAIRS=40   PAIRS=64   (~1040 held)
#   hold160 : PRESTEAL=1 HOLD=1 PRESTEAL_PAIRS=160  PAIRS=64   (~4160 held)
# All arms: SYNTH_CRED=1, settle 3000/20000, arm `slot1` (W2_SECOND=realcred).
# Safety: /data + /cache only; root-owned stray = RESULT (exit 8, stop).
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-2}"
BIN="${BIN:-glsc}"
B='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000;GHOSTLOCK_PAIRS=64'
H40="$B;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=40"
H160="$B;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=160"
OUT="abdrain-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
echo "BIN=$BIN N_per_arm=$N OUT=$OUT" | tee "$OUT/run.txt"
stop=0
for i in $(seq 1 "$N"); do
  for arm in hold40 hold160; do
    [ "$stop" = 1 ] && break
    case "$arm" in hold40) EK="$H40" ;; hold160) EK="$H160" ;; esac
    echo "=== attempt arm=$arm rep=$i ===" | tee -a "$OUT/run.txt"
    EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=300 bash afu-shot.sh slot1 2>&1 | tr -d '\r' \
      | tee "$OUT/$arm-$i.log" | grep -E "^\[(verdict|keep|stray|out)\]" | tee -a "$OUT/run.txt"
    v="$(grep -m1 '\[verdict\]' "$OUT/$arm-$i.log")"
    d="$(grep -m1 '^\[out\]' "$OUT/$arm-$i.log" | awk '{print $2}')"
    if [ -n "$d" ] && [ -f "$d/gl.log" ]; then
      echo "  --- reclaim / walks / rootness ---" | tee -a "$OUT/run.txt"
      grep -aE "order-2 pool: held|spray\] reclaim:|=== W1|=== W2|route won|child uid|doors open|beacon lead_uid" \
        "$d/gl.log" | head -22 | tee -a "$OUT/run.txt"
    fi
    case "$v" in *DOORS-OPEN*|*keep*|*exit\ 8*) echo "  *** stopping: $v" | tee -a "$OUT/run.txt"; stop=1 ;; esac
  done
done
echo "--- tally ---" | tee -a "$OUT/run.txt"
for a in hold40 hold160; do grep -aE '^\[verdict\]' "$OUT"/$a-*.log 2>/dev/null | sed "s/^/$a /" | tee -a "$OUT/run.txt"; done
echo "OUT=$OUT"
