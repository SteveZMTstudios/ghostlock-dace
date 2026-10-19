#!/usr/bin/env bash
# afu-magisk-best.sh [N] -- the round141 winning reclaim config PLUS the app's Magisk handoff.
#
# Reclaim config (proven in work/abfinal-1011_020622 to root the AFU shell route on the first
# attempt, where the recipe control panicked): SYNTH_CRED=1 + drain the order-2 list (PRESTEAL=1
# PRESTEAL_HOLD=1 PRESTEAL_PAIRS=40) + breadth (PAIRS=64), plus the W2 second shot (arm slot1).
# On top of that, the handoff keys that make the payload's post-root script invoke $HOME_DIR/magisk
# (the app's shim -> magisk_from_app.sh -> the manager's own runtime -> magiskd).
#
# Stop on DOORS-OPEN and report the Magisk state (the goal's actual deliverable), else next attempt.
# Safety: /data + /cache only; root-owned stray = RESULT (exit 8, stop, never reboot it).
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-3}"
BIN="${BIN:-glsc}"
EK='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000'
EK="$EK;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=40;GHOSTLOCK_PAIRS=64"
EK="$EK;GHOSTLOCK_HANDOFF=magisk;GHOSTLOCK_MAGISK_HOME=/data/adb/magisk;GHOSTLOCK_MAGISK_APPLY_POLICY=1;GHOSTLOCK_MAGISK_FROM_APP=com.topjohnwu.magisk;GHOSTLOCK_MAGISK_PROTECT_BOOT=1"
OUT="magbest-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
sh_(){ timeout 30 adb ${SERIAL:--s C101X36101815} shell "$1" 2>&1 | tr -d '\r'; }
echo "BIN=$BIN N=$N OUT=$OUT" | tee "$OUT/run.txt"
for i in $(seq 1 "$N"); do
  echo "=== attempt $i/$N ===" | tee -a "$OUT/run.txt"
  EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=420 bash afu-shot-sc0.sh slot1 2>&1 | tr -d '\r' \
    | tee "$OUT/attempt-$i.log" | grep -E '^\[(verdict|keep|stray|out)\]' | tee -a "$OUT/run.txt"
  v="$(grep -m1 '\[verdict\]' "$OUT/attempt-$i.log")"
  d="$(grep -m1 '^\[out\]' "$OUT/attempt-$i.log" | awk '{print $2}')"
  case "$v" in
    *DOORS-OPEN*|*keep*|*exit\ 8*)
      echo "  *** $v" | tee -a "$OUT/run.txt"
      echo "  --- payload: handoff / magisk / doors ---" | tee -a "$OUT/run.txt"
      grep -aiE "handoff|magisk|ksud|doors open|shell up|root channel|creds normalised" "$d/gl.log" 2>/dev/null | tail -25 | tee -a "$OUT/run.txt"
      echo "  --- magiskd / magisk / su ---" | tee -a "$OUT/run.txt"
      sh_ 'ps -A -o PID,USER,LABEL,NAME 2>/dev/null | grep -iE "magiskd|glsc"' | tee -a "$OUT/run.txt"
      sh_ '/debug_ramdisk/magisk -v 2>&1; echo rc=$?; ls -la /data/local/tmp/su 2>&1' | tee -a "$OUT/run.txt"
      break ;;
    *) echo "  (panic/give-up; next)" | tee -a "$OUT/run.txt" ;;
  esac
done
echo "OUT=$OUT"
