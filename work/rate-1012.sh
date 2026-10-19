#!/usr/bin/env bash
# =============================================================================
# rate-1012.sh <n> -- measure the end-to-end success rate of the round157
# configuration, one sample per clean boot.
#
# WHY A REBOOT PER SAMPLE: the delivery config leaves a ROOT-OWNED channel
# holder behind (that is the result, not garbage).  afu-shot.sh's stray guard
# refuses to measure on top of one -- correctly, because the machine is no
# longer in a known start state -- so each sample starts from a fresh boot.
#
# Config = the minimal necessary set from round157 (see work/round157-*.md):
#   fresh arm + LOCK_MM=1 + WITNESS_GATE=0 + MAX_ATTEMPTS=1
#             + SKIP_FINAL_EXEC=1 + SKIP_W2B=1
# SUCCESS = the harness verdict says result=DOORS-OPEN (doors=1), i.e. the
# payload printed "[GLROOT] payload: doors open" in its OWN log.  Anything else
# (PANIC/exited/timeout) counts as a miss and is recorded with its verdict.
# =============================================================================
set -u
N="${1:-4}"
BIN="${BIN:-gl236}"
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
KEY='GHOSTLOCK_LOCK_MM=1;GHOSTLOCK_WITNESS_GATE=0;GHOSTLOCK_MAX_ATTEMPTS=1;GHOSTLOCK_SKIP_FINAL_EXEC=1;GHOSTLOCK_SKIP_W2B=1'

ok=0; miss=0
for i in $(seq 1 "$N"); do
  echo "===== sample $i/$N $(date '+%H:%M:%S') ====="
  bi_before="$(timeout 10 adb $SERIAL shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')"
  timeout 60 adb $SERIAL reboot >/dev/null 2>&1
  # WAIT FOR A *DIFFERENT* boot_id, not merely for boot_completed=1.
  # Measured 2026-10-12 09:34: the first version of this script polled
  # `getprop sys.boot_completed` and read the STALE "1" from the boot that was
  # still running (adb reboot had not taken effect yet), so it launched on the
  # previous boot -- where the root channel holder from the previous sample was
  # still alive, the stray guard refused (correctly), and the sample was
  # recorded as a miss.  boot_id is the checkable field that distinguishes
  # "a new boot" from "the same boot".
  bi_after=""
  for w in $(seq 1 72); do
    sleep 5
    b="$(timeout 5 adb $SERIAL shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')"
    bi_after="$(timeout 5 adb $SERIAL shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')"
    [ "$b" = "1" ] && [ -n "$bi_after" ] && [ "$bi_after" != "$bi_before" ] && break
  done
  if [ -z "$bi_after" ] || [ "$bi_after" = "$bi_before" ]; then
    echo "[fatal] boot_id did not change (before=$bi_before after=$bi_after) -- refusing to measure"
    miss=$((miss+1)); continue
  fi
  echo "[boot] ${bi_before:0:8} -> ${bi_after:0:8}"
  sleep 10
  adb $SERIAL push "tools/ghostlock-app/$BIN" "/data/local/tmp/$BIN" >/dev/null 2>&1
  adb $SERIAL shell "chmod 755 /data/local/tmp/$BIN" >/dev/null 2>&1
  line="$(EXTRA_KV="$KEY" UNLOCK_PIN="${UNLOCK_PIN:-8848}" BIN="$BIN" WAIT="${WAIT:-300}" \
          bash afu-shot.sh fresh 2>&1 | grep -aE '^\[verdict\]' | tail -1)"
  echo "$line"
  case "$line" in
    *result=DOORS-OPEN*) ok=$((ok+1)) ;;
    *)                   miss=$((miss+1)) ;;
  esac
done
echo "===== SUMMARY: ok=$ok miss=$miss  (n=$N) ====="
