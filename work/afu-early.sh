#!/usr/bin/env bash
# =============================================================================
# afu-early.sh -- AFU A/B on "which reclaim is the earliest / fewest".
#
# WHY (2026-10-09, round133).  Aggregating every witness line in today's
# archives: the FIRST reclaim of a run lands far more often than the LATER ones.
#   * W1 (first reclaim, t~0.3 s)  lands 7/11 when the fire is quiet;
#   * the witnessed reclaims (W2b/W3, after the child fork + a second spray)
#     are HIT=2 MISS=9 (~18%).
# The payload's own source says the same thing (core/main.c:5103-5111):
#   "W1 always fires ~300 ms into the process, W2 always ~10 s in, after the
#    child fork + perf_find_task + a second spray.  Skipping W1 puts the cred
#    write on the timing that is known to work.  W2 needs no permissive state:
#    it rewrites the child's cred directly and there is no LSM hook on it."
#
# FALSIFIABLE PREDICTION (written BEFORE the run): if the reclaim hit rate
# DEGRADES with run age, then arm SKIP1 (skip W1 so the cred write is the first
# reclaim) must show a HIGHER walk_won / deeper stage than arm A0 more often
# than chance.  If SKIP1 panics at the same place as A0, the "run age" variable
# is dead and the failure is intrinsic to every reclaim.
#
# ARMS:
#   A0    = delivery recipe + strong settle gate                (control)
#   SKIP1 = A0 + GHOSTLOCK_SKIP_W1=1  (cred write is reclaim #1)
#   MAXA1 = A0 + GHOSTLOCK_MAX_ATTEMPTS=1 (fewest reclaims overall)
#
# Every shot goes through afu-shot.sh (AFU gate + regime.txt + per-key device
# read-back).  Only /data and /cache are written.  Root strays are NEVER rebooted
# by this driver -- it stops and reports them (root residue = the interface).
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
BIN="${BIN:-gl225}"
WAIT="${WAIT:-360}"
ROUNDS="${ROUNDS:-2}"
ARMS="${ARMS:-A0 SKIP1 MAXA1}"
GATE="GHOSTLOCK_CORE=3;GHOSTLOCK_SETTLE_MINMS=90000;GHOSTLOCK_SETTLE_MAXMS=180000"
LOG="afu-early-$(date '+%m%d_%H%M%S').log"

stray_root() {
  timeout 25 adb $SERIAL shell "ps -A -o USER,NAME 2>/dev/null | grep -cE '^root[[:space:]]+${BIN}'" 2>/dev/null | tr -d '\r'
}

{
  echo "########## AFU early-reclaim A/B  rounds=$ROUNDS  bin=$BIN  $(date '+%H:%M:%S') ##########"
  echo "########## gate: $GATE ##########"
  for r in $(seq 1 "$ROUNDS"); do
    for arm in $ARMS; do
      # a root-owned stray is a RESULT -> stop, never reboot it
      if [ "$(stray_root)" != "0" ] && [ "$(stray_root)" != "" ]; then
        echo "  [keep] root-owned $BIN present (previous run's root channel) -- STOPPING batch"
        break 3
      fi
      KA=
      case "$arm" in
        A0)    EK="$GATE" ;;
        # KA = A0 + `am kill-all` before the settle window (drop background apps
        # -> less direct reclaim -> fewer order-2 interlopers in the free->alloc
        # window).  Prior evidence: ultragoal 2026-10-06 "adb + am kill-all" table
        # (W2->W2b 2/6 vs 1/10 on the same payload).  KILL_ALL is a harness knob,
        # not a recipe key, so it rides the env, not EXTRA_KV.
        KA)    EK="$GATE"; KA=1 ;;
        # ★ ARM DEFECT (found 2026-10-09 21:39): the canonical recipe carries
        # GHOSTLOCK_FORCE_W1=1, and core/main.c checks FORCE_W1 *after* SKIP_W1
        # (main.c:5112-5135), so FORCE_W1 wins and W1 runs anyway -- the "SKIP1"
        # arm of the 20:38/21:04 batches never actually skipped W1.  FORCE_W1=0
        # must be part of the arm (EXTRA_KV is applied on top of the recipe).
        SKIP1) EK="$GATE;GHOSTLOCK_SKIP_W1=1;GHOSTLOCK_FORCE_W1=0" ;;
        MAXA1) EK="$GATE;GHOSTLOCK_MAX_ATTEMPTS=1" ;;
        # FP = the "free path open" ordering (upstream's): FLUSH bit0 pokes the
        # per-CPU partial list and PRESTEAL=2 seeds the UNMOVABLE order-2 pool so
        # the target slab's pageblock gets labelled UNMOVABLE.  The recipe pins
        # the OPPOSITE (FLUSH=0/PRESTEAL=0), and that choice was made from
        # churn-era runs -- it has NEVER been A/B'd under the quiet gate, which
        # is exactly when the PCP-vs-buddy ordering is the only variable left.
        FP)    EK="$GATE;GHOSTLOCK_FLUSH=3;GHOSTLOCK_PRESTEAL=2" ;;
      esac
      echo
      echo "--- r$r arm $arm ---"
      EXTRA_KV="$EK" UNLOCK_PIN="${UNLOCK_PIN:-8848}" BIN="$BIN" WAIT="$WAIT" KILL_ALL="${KA:-0}" \
        bash afu-shot.sh slot1 2>&1 | tr -d '\r' | grep -aE "^\[(verdict|out|keep|stray)\]" | tail -3
      d=$(ls -dt afu-*-slot1 2>/dev/null | head -1)
      [ -z "${d:-}" ] && { echo "  (no dir)"; continue; }
      fk=$(grep -aoE "\[settle\] firing: cpu-kwork-ji/s=[0-9]+" "$d/gl.log" 2>/dev/null | tail -1 | grep -oE "[0-9]+$")
      skip=$(grep -ac "SKIP_W1=1 -> going straight" "$d/gl.log" 2>/dev/null)
      # ARM VERIFICATION (the point of this batch): a "skip" that is undone by
      # FORCE_W1 (or vice versa) must be visible, not silent.  If the arm claims
      # skip but the log shows a W1 stage, the shot is NOT a valid sample.
      w1stage=$(grep -ac "^\[\*\] === W1:" "$d/gl.log" 2>/dev/null)
      badarm=""
      [ "$skip" != "0" ] && [ "$w1stage" != "0" ] && badarm=" ARM-BAD(skip-undone-by-FORCE_W1)"
      won=$(grep -ac "route won" "$d/gl.log" 2>/dev/null); won=${won:-0}
      ld=$(grep -ac "\[ckpt\] enforce=0 -- write LANDED" "$d/gl.log" 2>/dev/null); ld=${ld:-0}
      doo=$(grep -ac "doors open" "$d/gl.log" 2>/dev/null); doo=${doo:-0}
      hi=$(grep -ac "\-> HIT" "$d/gl.log" 2>/dev/null); hi=${hi:-0}
      mi=$(grep -ac "MISS(" "$d/gl.log" 2>/dev/null); mi=${mi:-0}
      oops=$(grep -ahoE "rt_mutex_adjust_prio_chain\+0x[0-9a-f]+" "$d"/ramoops.txt 2>/dev/null | tail -1)
      printf '  %-24s fire=%-4s skip=%s w1=%-2s won=%-2s landed=%-2s doors=%-2s hit/miss=%s/%s%s | %s\n' \
        "$d" "${fk:-?}" "${skip:-0}" "${w1stage:-0}" "$won" "$ld" "$doo" "$hi" "$mi" "${badarm}" "${oops:-<no oops>}"
    done
  done
  echo
  echo "########## done $(date '+%H:%M:%S') ##########"
} 2>&1 | tee "$LOG"
echo "LOGFILE=$LOG"
