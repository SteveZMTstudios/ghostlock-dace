#!/usr/bin/env bash
# afu-magisk-l1l2.sh [ROUNDS] -- autonomous run that does BOTH, in one device budget:
#   L2 (rate/structural): interleaved A/B  base (W1 runs)  vs  skip (GHOSTLOCK_SKIP_W1=1 + FORCE_W1=0)
#       -- hypothesis: W1 is unnecessary and fires too early (~300 ms); skipping it leaves ONE blind
#          reclaim instead of two -> doors rate ~20% -> ~45%.
#   L1 (deterministic): on ANY doors-open, capture the root-channel scene (ls -laZ, .gl*, enforce)
#       and drive the Magisk bring-up over the root channel; the scene pinpoints why the file channel
#       failed at publish time even though SELinux was already Permissive.
#
# Reclaim config = round141 best (SYNTH_CRED + hold-drain + breadth + W2 second shot), fresh home glh.
# Safety: /data + /cache only; reboot between attempts; stop early if a root-owned stray blocks measurement.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
ROUNDS="${1:-4}"
BIN="${BIN:-glsc}"
HOME_DIR=/data/local/tmp/glh
COMMON="GHOSTLOCK_HOME=$HOME_DIR;GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000"
COMMON="$COMMON;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=40;GHOSTLOCK_PAIRS=64"
COMMON="$COMMON;GHOSTLOCK_KEEP_PERMISSIVE=1"
COMMON="$COMMON;GHOSTLOCK_HANDOFF=magisk;GHOSTLOCK_MAGISK_HOME=$HOME_DIR/magisk;GHOSTLOCK_MAGISK_APPLY_POLICY=1;GHOSTLOCK_MAGISK_FROM_APP=com.topjohnwu.magisk;GHOSTLOCK_MAGISK_PROTECT_BOOT=1"
BASE="$COMMON;GHOSTLOCK_FORCE_W1=1;GHOSTLOCK_SKIP_W1=0"
SKIP="$COMMON;GHOSTLOCK_FORCE_W1=0;GHOSTLOCK_SKIP_W1=1"
OUT="l1l2-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
echo "BIN=$BIN ROUNDS=$ROUNDS OUT=$OUT" | tee "$OUT/run.txt"
sh_(){ timeout 30 adb ${SERIAL:--s C101X36101815} shell "$1" 2>&1 | tr -d '\r'; }
reboot_and_wait(){ adb ${SERIAL:--s C101X36101815} reboot >/dev/null 2>&1; for i in $(seq 1 50); do sleep 6; [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && return 0; done; return 1; }
# patch launcher home once (idempotent)
sh_ "grep -q 'GHOSTLOCK_HOME=$HOME_DIR' /data/local/tmp/run.sh || sed -i 's#^export GHOSTLOCK_HOME=.*#export GHOSTLOCK_HOME=$HOME_DIR#' /data/local/tmp/run.sh; grep -n GHOSTLOCK_HOME /data/local/tmp/run.sh" | tee -a "$OUT/run.txt"

run_doors_sequence(){
  local tag="$1" d="$2"
  echo "  *** DOORS-OPEN ($tag) -- L1 scene capture + Magisk drive" | tee -a "$OUT/run.txt"
  echo "  --- [scene] enforce / home listing / channel files ---" | tee -a "$OUT/run.txt"
  sh_ "getenforce; echo ---; ls -laZ $HOME_DIR/ 2>&1; echo ---; ls -laZ /data/local/tmp/.gl* 2>&1" | tee -a "$OUT/run.txt"
  echo "  --- [scene] payload channel lines ---" | tee -a "$OUT/run.txt"
  sh_ "grep -aE 'file channel|runtime home|purge|doors open|shell up|enforce=' /data/local/tmp/gl.out 2>/dev/null | tail -8" | tee -a "$OUT/run.txt"
  echo "  --- [drive] $HOME_DIR/su -c id ---" | tee -a "$OUT/run.txt"
  sh_ "$HOME_DIR/su -c id 2>&1" | tee -a "$OUT/run.txt"
  echo "  --- [drive] shim --daemon ---" | tee -a "$OUT/run.txt"
  sh_ "$HOME_DIR/su -c 'GHOSTLOCK_MAGISK_FROM_APP=com.topjohnwu.magisk GHOSTLOCK_MAGISK_HOME=$HOME_DIR/magisk sh /data/local/tmp/magisk --daemon' 2>&1 | tail -25" | tee -a "$OUT/run.txt"
  sleep 10
  echo "  --- [verify] magiskd / magisk -v / su ---" | tee -a "$OUT/run.txt"
  sh_ 'ps -A -o PID,USER,LABEL,NAME 2>/dev/null | grep -iE "magiskd|magisk"' | tee -a "$OUT/run.txt"
  sh_ "$HOME_DIR/su -c '/debug_ramdisk/magisk -v; echo rc=\$?' 2>&1" | tee -a "$OUT/run.txt"
  sh_ "$HOME_DIR/su -c id 2>&1" | tee -a "$OUT/run.txt"
  echo "  --- [verify] shim log tail ---" | tee -a "$OUT/run.txt"
  sh_ "tail -30 $HOME_DIR/magisk-shim.log 2>&1; tail -20 /data/local/tmp/magisk-shim.log 2>&1" | tee -a "$OUT/run.txt"
  [ -n "$d" ] && cp -f "$d/gl.log" "$OUT/$tag-gl.log" 2>/dev/null
}
for r in $(seq 1 "$ROUNDS"); do
  for arm in base skip; do
    case "$arm" in base) EK="$BASE" ;; skip) EK="$SKIP" ;; esac
    echo "=== round $r arm=$arm ===" | tee -a "$OUT/run.txt"
    EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=420 bash afu-shot-sc0.sh slot1 2>&1 | tr -d '\r' \
      | tee "$OUT/$arm-$r.log" | grep -E '^\[(verdict|keep|stray|out)\]' | tee -a "$OUT/run.txt"
    v="$(grep -m1 '\[verdict\]' "$OUT/$arm-$r.log")"
    d="$(grep -m1 '^\[out\]' "$OUT/$arm-$r.log" | awk '{print $2}')"
    # arm integrity for skip: the log must NOT contain "=== W1"
    if [ "$arm" = "skip" ] && [ -n "$d" ] && [ -f "$d/gl.log" ]; then
      w1n="$(grep -ac '=== W1' "$d/gl.log")"
      echo "  [arm-check] skip: '=== W1' occurrences = $w1n (must be 0)" | tee -a "$OUT/run.txt"
    fi
    case "$v" in
      *DOORS-OPEN*|*keep*|*exit\ 8*)
        run_doors_sequence "$arm-r$r" "$d"
        echo "=== restoring (reboot) ===" | tee -a "$OUT/run.txt"
        reboot_and_wait; break ;;
      *) echo "  (panic/give-up; next)" | tee -a "$OUT/run.txt" ;;
    esac
  done
done
echo "--- tally ---" | tee -a "$OUT/run.txt"
for a in base skip; do grep -aE '^\[verdict\]' "$OUT"/$a-*.log 2>/dev/null | sed "s/^/$a /" | tee -a "$OUT/run.txt"; done
echo "OUT=$OUT"
