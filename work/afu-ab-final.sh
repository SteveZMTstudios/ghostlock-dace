#!/usr/bin/env bash
# afu-ab-final.sh [N_PER_ARM] -- the closing AFU A/B, with the W2 second shot RESTORED.
#
# Why this exists (correction to afu-ab-presteal-hold.sh / afu-ab-breadth.sh): those used the `sc0`
# arm (GHOSTLOCK_W2_SECOND= empty), which is WRONG for the cred stage. main.c:~908: this port's shape-A
# write stores at `target` only when `*(target+8) != 0`, and for cred (`task+0x798`) that slot is
# `cached_requested_key`, which this kernel never sets -- so the FIRST cred shot is diverted to +0x8
# and the SAME-PAGE SECOND shot is what actually lands. Confirmed on device: afu-1011_020116-sc0 won
# walk#2 with value=page+0x2000 (our synth cred) and still logged `child uid = 2000 -- NOT rooted`.
# So the reach-W1 signal from those A/Bs stands (W1's first shot does land: `[ckpt] enforce=0 -- write
# LANDED`), but the door outcome was confounded. This run restores `slot1` and varies ONLY the
# reclaim config:
#   ctrl : GHOSTLOCK_PRESTEAL=0                     PAIRS=48   (today's recipe)
#   best : GHOSTLOCK_PRESTEAL=1 HOLD=1 PAIRS_PRESTEAL=40   PAIRS=64   (drain + breadth)
#
# All arms: SYNTH_CRED=1, settle 3000/20000, arm `slot1` (W2_SECOND=realcred).
# Safety: /data + /cache only; root-owned stray = RESULT (exit 8, stop, never reboot it).
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-2}"
BIN="${BIN:-glsc}"
B='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000'
CTRL="$B;GHOSTLOCK_PRESTEAL=0;GHOSTLOCK_PAIRS=48"
BEST="$B;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=40;GHOSTLOCK_PAIRS=64"
OUT="abfinal-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
echo "BIN=$BIN N_per_arm=$N OUT=$OUT" | tee "$OUT/run.txt"
stop=0
for i in $(seq 1 "$N"); do
  for arm in ctrl best; do
    [ "$stop" = 1 ] && break
    case "$arm" in ctrl) EK="$CTRL" ;; best) EK="$BEST" ;; esac
    echo "=== attempt arm=$arm rep=$i ===" | tee -a "$OUT/run.txt"
    EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=300 bash afu-shot-sc0.sh slot1 2>&1 | tr -d '\r' \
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
for a in ctrl best; do grep -aE '^\[verdict\]' "$OUT"/$a-*.log 2>/dev/null | sed "s/^/$a /" | tee -a "$OUT/run.txt"; done
echo "OUT=$OUT"
