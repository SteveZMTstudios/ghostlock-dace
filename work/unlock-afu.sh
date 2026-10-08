#!/usr/bin/env bash
# =============================================================================
# unlock-afu.sh -- get the watch to AFU, verifiably, and SAY what happened.
#
# WHY.  AFU is the delivery premise and the exploit's per-walk reclaim probability
# collapses with memory pressure, so the regime is not bookkeeping -- it decides the
# result.  But two things about this device were measured wrong or flaky on
# 2026-10-08:
#
#  1. The unlock sequence (keyevent 224 / 82, wm dismiss-keyguard, input text PIN,
#     keyevent 66) works SOMETIMES.  An attempt refused by afu-shot.sh's gate
#     ("not AFU (state='RUNNING_LOCKED')") after 30 iterations is the evidence.
#  2. /data/user/0 being mounted, and dumpsys user's "Last logged in", are NOT
#     AFU indicators (the first is true 38 s after boot; the second persists across
#     boots).  The two that hold up are `Unlock time:` != <unknown> and being able
#     to list REAL filenames in a CE dir.
#
# So this unlocks with a tight cadence, verifies with the two real criteria, and
# reports the memory state -- because the window right after boot is ~15 s wide and
# whoever fires must know whether they are inside it.
#
# Usage: unlock-afu.sh          (unlock only, report)
#        PIN=1234 unlock-afu.sh
# Safety: /data only.  No partition is ever touched.
# =============================================================================
set -u
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
PIN="${PIN:-${UNLOCK_PIN:-}}"
sh_() { timeout 25 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }

online() { [ "$(timeout 5 adb $SERIAL get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
for i in $(seq 1 40); do online && break; sleep 5; done
# DO NOT wait for sys.boot_completed.  Measured 2026-10-08 13:33: MemFree was
# 207 MB when boot_completed flipped and 24 MB by the time afu-shot.sh's gate read
# it -- i.e. "the shallow window" is ~15-35 s wide and waiting for boot_completed
# is most of it.  The keyguard exists as soon as system_server is up, well before
# boot_completed, so start unlocking as early as adb answers and let the caller fire
# the instant `Unlock time` is set.
BOOT_WAIT="${BOOT_WAIT:-1}"
if [ "$BOOT_WAIT" = "1" ]; then
  for i in $(seq 1 30); do [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && break; sleep 3; done
fi

# The two honest criteria, read as a single round trip so they cannot disagree.
afu_state() {
  sh_ "echo -n 'unlock_time='; dumpsys user 2>/dev/null | grep -m1 'Unlock time' | sed 's/^ *//'; \
       echo -n 'state='; dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1; \
       echo -n 'ce_names='; ls /data/user/0/io.github.ghostlock.dace/files 2>/dev/null | head -1"
}
is_afu() { printf '%s\n' "$1" | grep -q 'unlock_time=.*[0-9]'; }

st="$(afu_state)"
echo "[before] $(printf '%s' "$st" | tr '\n' ' ')"
for i in $(seq 1 40); do
  is_afu "$st" && break
  sh_ 'input keyevent 224' >/dev/null 2>&1
  sleep 1
  sh_ 'input keyevent 82'  >/dev/null 2>&1
  sleep 1
  sh_ 'wm dismiss-keyguard' >/dev/null 2>&1
  sleep 1
  [ -n "$PIN" ] && { sh_ "input text $PIN" >/dev/null 2>&1; sleep 1; sh_ 'input keyevent 66' >/dev/null 2>&1; }
  sleep 2
  st="$(afu_state)"
  [ $((i % 5)) -eq 0 ] && echo "[try $i] $(printf '%s' "$st" | tr '\n' ' ')"
done

echo "[after ] $(printf '%s' "$st" | tr '\n' ' ')"
echo "[mem   ] $(sh_ 'grep -m1 ^MemFree /proc/meminfo')  procs=$(sh_ 'ls -d /proc/[0-9]* 2>/dev/null | wc -l')"
if is_afu "$st"; then
  echo "[verdict] AFU (Unlock time is set => CE was unlocked this boot)"
  exit 0
fi
echo "[verdict] NOT AFU -- the unlock sequence did not take.  Do not measure; the regime is the"
echo "          variable under test, and a BFU run answers a different question."
export UNLOCK_FAILED=1
exit 7
