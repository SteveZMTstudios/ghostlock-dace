#!/usr/bin/env bash
# afu-ab-sc-balloon.sh [N_PER_ARM] -- bounded, INTERLEAVED A/B of the AFU shell route
# with the synth-cred payload (glsc 59b93920) testing the UNTESTED balloon-release
# reclaim fix against the dominant +0x4b8 (reclaim-miss) class.
#
# Arms (interleaved, so machine drift cannot masquerade as an arm effect):
#   base       : synth cred                                  (control)
#   bal12      : base + GHOSTLOCK_BALLOON_MB=12 + RELEASE=1  (the 10-07 n=3 signal)
#   bal48      : base + GHOSTLOCK_BALLOON_MB=48 + RELEASE=1  (dose-response)
#
# Every attempt goes through afu-shot.sh slot1, which already: enforces AFU with a
# written regime.txt, verifies the arm read-back on the DEVICE, refuses to reboot a
# root-owned stray (exit 8 = the RESULT), and reports a verdict from the run's own log.
#
# Settle is pinned to the certified 3000/20000 for BOTH arms (neutral in the 10-09
# tally, and 3 minutes cheaper per attempt).
# Safety: /data + /cache only; no partition writes; device left disarmed by the harness.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-3}"
BIN="${BIN:-glsc}"
BASE='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000'
BAL12="$BASE;GHOSTLOCK_BALLOON_MB=12;GHOSTLOCK_BALLOON_RELEASE=1"
BAL48="$BASE;GHOSTLOCK_BALLOON_MB=48;GHOSTLOCK_BALLOON_RELEASE=1"
OUT="abscballoon-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
echo "BIN=$BIN N_per_arm=$N OUT=$OUT" | tee "$OUT/run.txt"

stop=0
for i in $(seq 1 "$N"); do
  for arm in base bal12 bal48; do
    [ "$stop" = 1 ] && break
    case "$arm" in
      base)  EK="$BASE" ;;
      bal12) EK="$BAL12" ;;
      bal48) EK="$BAL48" ;;
    esac
    echo "=== attempt arm=$arm rep=$i ===" | tee -a "$OUT/run.txt"
    EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=300 bash afu-shot.sh slot1 2>&1 | tr -d '\r' \
      | tee "$OUT/$arm-$i.log" | grep -E "^\[(verdict|keep|stray|out|config)\]" | tee -a "$OUT/run.txt"
    v="$(grep -m1 '\[verdict\]' "$OUT/$arm-$i.log")"
    d="$(grep -m1 '^\[out\]' "$OUT/$arm-$i.log" | awk '{print $2}')"
    echo "  dir=$d" | tee -a "$OUT/run.txt"
    case "$v" in
      *DOORS-OPEN*|*keep*|*exit\ 8*)
        echo "  *** stopping: $v" | tee -a "$OUT/run.txt"; stop=1 ;;
    esac
  done
done
echo "--- tally ---" | tee -a "$OUT/run.txt"
grep -aE '^\[verdict\]' "$OUT"/base-*.log 2>/dev/null | sed 's/^/base  /' | tee -a "$OUT/run.txt"
grep -aE '^\[verdict\]' "$OUT"/bal12-*.log 2>/dev/null | sed 's/^/bal12 /' | tee -a "$OUT/run.txt"
grep -aE '^\[verdict\]' "$OUT"/bal48-*.log 2>/dev/null | sed 's/^/bal48 /' | tee -a "$OUT/run.txt"
echo "OUT=$OUT"
