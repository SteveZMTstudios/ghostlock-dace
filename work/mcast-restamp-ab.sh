#!/usr/bin/env bash
# =============================================================================
# mcast-restamp-ab.sh -- paired, interleaved A/B on GHOSTLOCK_MCAST_RESTAMP.
#
# WHY THIS KNOB (fops.c, the MCAST_RESTAMP note above do_multicast_fake_lock_route):
#
#   AFU tally for the mcast route is 0/16.  12 of those died at
#   rt_mutex_adjust_prio_chain+0x4b8 with x27 == our own fake_lock (page+0xe80)
#   and [x27+0x10] a USER address ending in ...ff0, and 4 at +0x1b0 with the
#   same x27 but a zero word.  The port already recorded that exact signature on
#   2026-10-03 (main.c, next to consumer_inflight): "the page is ours, but the
#   lock word read out of the stamp was the in-flight syscall's buffer pointer".
#
#   The stamp is 264 bytes in THIS thread's dead futex frame at stack depth
#   [Ein+0x250, Ein+0x358]; the consumer reads it from another core.  "Keep the
#   thread out of the kernel" is necessary but not sufficient -- a timer tick
#   preempts a spinning thread and the scheduler's frames go deeper than
#   Ein+0x358.  On a quiet BFU machine the spinner is never preempted, which is
#   why the port works there and never at AFU.
#
#   GHOSTLOCK_MCAST_RESTAMP re-issues the (idempotent) stamping setsockopt in a
#   tight loop until consumer_done_seq reaches this seq.  The stamp's age is
#   then bounded by one round no matter how long the consumer takes or how often
#   this thread is preempted.  =0 restores the old single-stamp + fixed spin.
#
# FALSIFIABLE PREDICTION, written before the run:
#   If the AFU failure is the stamp ageing, arm B (restamp on) lands the walk on
#   a materially higher fraction of attempts than arm A (=0), visible as
#   fewer +0x4b8/+0x1b0 Oops and -- the real prize -- the first doors-open at
#   AFU.  If both arms are still 0/N with the same site histogram, the stamp
#   ageing is NOT the AFU variable and this note is wrong.
#
# WHY INTERLEAVED: consecutive batches are not comparable on this device (see
# presteal-mode-ab.sh).  Arms cycle inside one session.
#
# ARM VERIFICATION comes from each attempt's own log:
#   restamp off -> "mcast route done=... restamps=0"
#   restamp on  -> "mcast route done=... restamps=<N>"
# and the run must be at AFU: "[regime] confirmed AFU (RUNNING_UNLOCKED)".
#
# Safety: /data only.  Never a partition, never persist.
# =============================================================================
set -u
cd "$(dirname "$0")"
ROUNDS="${ROUNDS:-4}"
BIN_="${BIN:-gl222}"
PIN="${UNLOCK_PIN:-8848}"

echo "############ mcast RESTAMP A/B: rounds=$ROUNDS bin=$BIN_ ############"
for r in $(seq 1 "$ROUNDS"); do
  for arm in A B; do
    if [ "$arm" = A ]; then kv="GHOSTLOCK_MCAST_RESTAMP=0"; else kv="GHOSTLOCK_MCAST_RESTAMP=50000"; fi
    echo "########## round $r  arm $arm  RESTAMP=${kv#*=}  $(date '+%H:%M:%S')"
    # One variable.  PAIRS / PRESTEAL_PAIRS / PRESTEAL / W2_SECOND stay exactly
    # as in the settled baseline (the sweep script pins them), so the only
    # difference between the two arms is the stamp-refresh loop.
    # NO filter pipe: it would block-buffer the whole stream.
    EXTRA_KV="$kv" BIN="$BIN_" VALUES=40 PER_VAL=1 \
      AFU=1 UNLOCK_PIN="$PIN" \
      bash presteal-sweep.sh 2>&1
  done
done
echo "=== MCAST RESTAMP A/B DONE $(date '+%H:%M:%S') ==="
