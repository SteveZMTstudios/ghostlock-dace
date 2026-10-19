#!/usr/bin/env bash
# afu-ab-sc-nosecond.sh [N_PER_ARM] -- bounded, INTERLEAVED AFU A/B on the synth-cred payload
# (glsc 59b93920) testing whether DROPPING W2's same-page second (real_cred) write improves the rate.
#
# Why: with the ported synthetic credential the child takes the round140 early-out the moment
# getuid()==0 (task->cred = our synthetic cred), so the real_cred second shot is NOT required to
# root -- but its same-page walk is itself a crash source. Measured 10-11 01:22 (afu-1011_012208):
# W1 landed, W2-first landed (value=page+0x2000 = our cred), and the run then died at
# rt_mutex_adjust_prio_chain+0x14ac DURING the second (real_cred) walk -> doors=0.
#
# Arms (interleaved):
#   sc0   : SYNTH_CRED=1 + GHOSTLOCK_W2_SECOND=          (no second shot)     <- candidate delivery
#   slot1 : SYNTH_CRED=1 + GHOSTLOCK_W2_SECOND=realcred  (control, today's cfg)
#
# Settle pinned to the certified 3000/20000 for both. Uses afu-shot-sc0.sh (a copy of afu-shot.sh
# with the extra `sc0` arm) so the original harness is untouched.
# Safety: /data + /cache only; no partition writes; root-owned stray = RESULT (exit 8, stop).
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-3}"
BIN="${BIN:-glsc}"
BASE='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000'
OUT="abscnos-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
echo "BIN=$BIN N_per_arm=$N OUT=$OUT" | tee "$OUT/run.txt"

stop=0
for i in $(seq 1 "$N"); do
  for arm in sc0 slot1; do
    [ "$stop" = 1 ] && break
    echo "=== attempt arm=$arm rep=$i ===" | tee -a "$OUT/run.txt"
    EXTRA_KV="$BASE" UNLOCK_PIN=8848 BIN="$BIN" WAIT=300 bash afu-shot-sc0.sh "$arm" 2>&1 | tr -d '\r' \
      | tee "$OUT/$arm-$i.log" | grep -E "^\[(verdict|keep|stray|out|config)\]" | tee -a "$OUT/run.txt"
    v="$(grep -m1 '\[verdict\]' "$OUT/$arm-$i.log")"
    case "$v" in
      *DOORS-OPEN*|*keep*|*exit\ 8*)
        echo "  *** stopping: $v" | tee -a "$OUT/run.txt"; stop=1 ;;
    esac
  done
done
echo "--- tally ---" | tee -a "$OUT/run.txt"
grep -aE '^\[verdict\]' "$OUT"/sc0-*.log 2>/dev/null | sed 's/^/sc0   /' | tee -a "$OUT/run.txt"
grep -aE '^\[verdict\]' "$OUT"/slot1-*.log 2>/dev/null | sed 's/^/slot1 /' | tee -a "$OUT/run.txt"
echo "OUT=$OUT"
