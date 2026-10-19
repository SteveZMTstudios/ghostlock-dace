#!/usr/bin/env bash
# afu-streak.sh [MAX] -- run the round141 WINNING reclaim config until THREE CONSECUTIVE successes,
# which is the user's delivery bar.  A "success" = DOORS-OPEN (the app-route jailbreak produced a
# live root channel: `[GLROOT] doors open` + `shell up` + a root process in u:r:kernel:s0).
#
# Config (proven in work/abfinal-1011_020622: recipe control 0/2 walk_won=0 vs this config
# DOORS-OPEN on the FIRST attempt):
#   SYNTH_CRED=1 + drain the order-2 list (PRESTEAL=1 HOLD=1 PRESTEAL_PAIRS=40) + breadth (PAIRS=64)
#   + arm slot1 (W2_SECOND=realcred -- REQUIRED: shape A diverts the first cred shot to +0x8)
#   + the app's Magisk handoff keys, so a successful run also attempts the full Magisk bring-up.
#
# Between attempts the device is REBOOTED unconditionally: a DOORS-OPEN leaves a live root channel
# (afu-shot.sh refuses to run on top of a root-owned stray, correctly), and a panic reboots anyway.
# That is the only honest way to make "consecutive" mean consecutive.
#
# Post-verdict settle: after DOORS-OPEN the harness stops immediately, but the Magisk handoff (shim ->
# assemble from the manager APK -> magiskd) needs a few more seconds, so we wait SETTLE s and report
# magiskd as a SECONDARY field (a run can be a root success without the handoff having finished).
# Safety: /data + /cache only; no partition writes.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
MAX="${1:-15}"
BIN="${BIN:-glsc}"
SETTLE="${SETTLE:-60}"
EK='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000'
EK="$EK;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=40;GHOSTLOCK_PAIRS=64"
EK="$EK;GHOSTLOCK_HANDOFF=magisk;GHOSTLOCK_MAGISK_HOME=/data/adb/magisk;GHOSTLOCK_MAGISK_APPLY_POLICY=1;GHOSTLOCK_MAGISK_FROM_APP=com.topjohnwu.magisk;GHOSTLOCK_MAGISK_PROTECT_BOOT=1"
OUT="streak-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
sh_(){ timeout 30 adb ${SERIAL:--s C101X36101815} shell "$1" 2>&1 | tr -d '\r'; }
waitboot(){ for i in $(seq 1 50); do sleep 6; [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && return 0; done; return 1; }
cleanboot(){ adb ${SERIAL:--s C101X36101815} reboot >/dev/null 2>&1; waitboot; }

echo "BIN=$BIN MAX=$MAX SETTLE=$SETTLE OUT=$OUT" | tee "$OUT/run.txt"
streak=0; best=0
for i in $(seq 1 "$MAX"); do
  echo "=== attempt $i/$MAX  streak=$streak ===" | tee -a "$OUT/run.txt"
  EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=300 bash afu-shot-sc0.sh slot1 2>&1 | tr -d '\r' \
    | tee "$OUT/attempt-$i.log" | grep -E '^\[(verdict|keep|stray|out)\]' | tee -a "$OUT/run.txt"
  v="$(grep -m1 '\[verdict\]' "$OUT/attempt-$i.log")"
  d="$(grep -m1 '^\[out\]' "$OUT/attempt-$i.log" | awk '{print $2}')"
  ok=0
  case "$v" in *DOORS-OPEN*) ok=1 ;; esac
  if [ "$ok" = 1 ]; then
    streak=$((streak+1)); [ "$streak" -gt "$best" ] && best="$streak"
    mk=""
    if [ "$SETTLE" -gt 0 ]; then
      echo "  settling ${SETTLE}s for the Magisk handoff..." | tee -a "$OUT/run.txt"
      sleep "$SETTLE"
      mk="$(sh_ 'ps -A -o USER,NAME 2>/dev/null | grep -c magiskd')"
      echo "  magiskd count=$mk" | tee -a "$OUT/run.txt"
      sh_ '/debug_ramdisk/magisk -v 2>&1' | tee -a "$OUT/run.txt"
    fi
    echo "  SUCCESS #$streak (consecutive=$streak best=$best) magiskd=$mk dir=$d" | tee -a "$OUT/run.txt"
  else
    echo "  FAIL (resets streak; was $streak)" | tee -a "$OUT/run.txt"
    streak=0
  fi
  echo "  --- summary: attempt $i ok=$ok streak=$streak best=$best ---" | tee -a "$OUT/run.txt"
  if [ "$streak" -ge 3 ]; then
    echo "*** DELIVERABLE: THREE CONSECUTIVE SUCCESSES (attempts used: $i) ***" | tee -a "$OUT/run.txt"
    break
  fi
  cleanboot
done
echo "--- final: best_consecutive=$best over $((i)) attempts ---" | tee -a "$OUT/run.txt"
echo "OUT=$OUT"
