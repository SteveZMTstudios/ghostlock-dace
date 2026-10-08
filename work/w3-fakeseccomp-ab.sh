#!/usr/bin/env bash
# =============================================================================
# w3-fakeseccomp-ab.sh -- does the W3 kernel write land at all?
#
# WHY: W3 has never been executed in this tree.  The shell/adb flow has no
# seccomp filter, so the payload prints "no app seccomp filter (adb/shell flow);
# skipping W3" and the stage is skipped -- every archived run says that.  The
# port's entire W3 evidence is one line from 2026-10-03: "W3 routed 12/12 while
# the child's own beacon reported seccomp=2 on all three attempts".
#
# The code's own diagnosis of that line (main.c, "W3 MODE VALUE (gl182)"):
#   a ZERO value cannot be written by this primitive at all -- value != 0 takes
#   the UNCONDITIONAL arm *(target) = value, value == 0 falls back to the
#   CONDITIONAL arm which stores at `target` only when *(target) happens to equal
#   the node address.  W1 (value = base+0x100) and W2 (value = init_cred) land;
#   W3, which needs ZERO (seccomp.mode = SECCOMP_MODE_DISABLED), never did.
# The fix written for it is GHOSTLOCK_W3_MODE_VALUE=0x100000000: non-zero, so it
# takes the unconditional arm, and its low 4 bytes are zero, so the int at
# seccomp.mode becomes 0.  History: 65 archived uses of =0 and exactly ONE of
# =0x100000000, and the app recipe still ships =0.
#
# INSTRUMENT: GHOSTLOCK_FAKE_SECCOMP=1 installs a `return SECCOMP_RET_ALLOW`
# filter in the payload itself.  It blocks nothing, but it is a real filter, so
# /proc/self/status reports Seccomp: 2 and every forked child inherits it -- the
# state W3 exists to undo.  That makes the shell flow exercise W3 in the regime
# where W1/W2 actually land, so the question can be answered at BFU without the
# app domain and without AFU.
#
# ARMS
#   A = FAKE_SECCOMP=1, W3_MODE_VALUE=0           (the shipped config; a POSITIVE
#       CONTROL: W3 must run and must NOT clear the filter, i.e. lead_seccomp=2)
#   B = FAKE_SECCOMP=1, W3_MODE_VALUE=0x100000000 (the gl182 fix)
#
# CRITERION, per attempt, read from that attempt's OWN log (never the launcher):
#   reached  "W3: TIF_SECCOMP+mode attempt"        -> W3 actually ran
#   LANDED   "W3 beacon: THE TASK WE WROTE (the leader) reports seccomp=0"
#            or "child seccomp fully bypassed"
#   MISSED   "W3 seccomp clear failed"
# A run that never reaches W3 is NOT a data point (it just means W1/W2 did not
# land that time) -- it is counted separately so it cannot be mistaken for a W3
# result.  Prediction: A -> MISSED, B -> LANDED.  If B is also MISSED, the
# value-zero analysis is wrong and that comment must be rewritten.
#
# WHY BFU: that is where W1/W2 land (~1 run in 4).  W3 is a property of the write
# primitive, not of the regime.
#
# Safety: /data only.  Never a partition, never persist.
# =============================================================================
set -u
cd "$(dirname "$0")"
ROUNDS="${ROUNDS:-8}"
BIN_="${BIN:-gl223}"

echo "############ W3 fake-seccomp A/B: rounds=$ROUNDS bin=$BIN_ ############"
for r in $(seq 1 "$ROUNDS"); do
  for arm in A B; do
    if [ "$arm" = A ]; then
      kv="GHOSTLOCK_FAKE_SECCOMP=1;GHOSTLOCK_W3_MODE_VALUE=0"
    else
      kv="GHOSTLOCK_FAKE_SECCOMP=1;GHOSTLOCK_W3_MODE_VALUE=0x100000000"
    fi
    echo "########## round $r  arm $arm  $(date '+%H:%M:%S')  $kv"
    # AFU=0: measured at BFU on purpose -- see WHY BFU above.
    # No filter pipe: it would block-buffer the whole stream.
    EXTRA_KV="$kv" BIN="$BIN_" VALUES=40 PER_VAL=1 AFU=0 \
      bash presteal-sweep.sh 2>&1
    # Post-attempt verdict, from the archived log of the attempt just made.
    d="$(ls -dt sweep-* 2>/dev/null | head -1)"
    for f in "$d"/presteal40-a*.log; do
      [ -f "$f" ] || continue
      if grep -qa "W3: TIF_SECCOMP+mode" "$f"; then
        if grep -qaE "W3 beacon: THE TASK WE WROTE|child seccomp fully bypassed" "$f"; then
          echo "[W3VERDICT] arm=$arm r=$r LANDED  ($(basename "$f"))"
        else
          echo "[W3VERDICT] arm=$arm r=$r MISSED  ($(basename "$f"))"
        fi
      else
        echo "[W3VERDICT] arm=$arm r=$r no-w3 (W1/W2 did not land; not a data point)"
      fi
    done
  done
done
echo "=== W3 FAKE-SECCOMP A/B DONE $(date '+%H:%M:%S') ==="
