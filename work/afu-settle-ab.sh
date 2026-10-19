#!/usr/bin/env bash
# =============================================================================
# afu-settle-ab.sh -- AFU rate A/B on the SETTLE gate.
#
# WHY.  core/util.c:795-880 (the gate's own comment) records the project's
# measurement: runs whose settle reached its ABSOLUTE threshold hit the first
# walk 6/7; runs that burned the 20 s cap hit it 27/57.  The gate was then
# switched to a RELATIVE criterion ("fire when this run is near its own best"),
# and settle_calm() deliberately returns 0 (no absolute floor) for the
# cpu-kwork-ji/s metric -- so a machine that sits at 128 will happily fire at
# 128.  Our own n=14 over today's archives reproduces the same split:
#     firing cpu-kwork-ji/s <= 37  -> doors 3/4   (6 / 24 / 25 / 37)
#     firing cpu-kwork-ji/s >= 67  -> doors 1/9   (67 128 129 130 143 154 166 180 186)
# The recipe caps the wait at SETTLE_MAXMS=20000, and the knob's own doc says
# MINMS is "the 'wait a few hundred seconds after unlock' knob" because
# "deferred app starts, sync, services coming up can land later than the first
# quiet window".
#
# ARM B therefore waits 90 s minimum / 180 s cap instead of 3 / 20 s.
# FALSIFIABLE PREDICTION (written before the run): arm B's `[settle] firing:`
# value drops to <=40 AND its doors rate rises; if the firing value stays high
# and the rate does not move, this hypothesis is dead.
#
# The metric is system-wide (cpu_kwork_jiffies sums /proc/stat over all CPUs),
# so this arm is independent of GHOSTLOCK_CORE (which moves the route to an
# IRQ-free core; see afu-core-*).
#
# Safety: only /data and /cache are touched.  The device is rebooted ONLY to
# clear a ROOT-owned stray (a previous run's root channel), which is what makes
# a rate study possible at all -- panics reboot by themselves, successes do not.
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
BIN="${BIN:-gl225}"
WAIT="${WAIT:-420}"
ROUNDS="${ROUNDS:-5}"
LOG="afu-settle-$(date '+%m%d_%H%M%S').log"

stray_root() {
  timeout 25 adb $SERIAL shell "ps -A -o USER,NAME 2>/dev/null | grep -cE '^root[[:space:]]+gl225'" 2>/dev/null | tr -d '\r'
}
wait_boot() {
  for i in $(seq 1 40); do
    [ "$(timeout 5 adb $SERIAL shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && { sleep 8; return 0; }
    sleep 5
  done
  return 1
}
clear_stray_if_any() {
  if [ "$(stray_root)" != "0" ]; then
    echo "  [policy] root-owned stray present (a previous run's root channel) -> adb reboot to clear"
    adb $SERIAL reboot >/dev/null 2>&1
    wait_boot
  fi
}

{
  echo "########## AFU rate A/B: SETTLE_MINMS=90000+MAXMS=180000 vs delivery config ##########"
  echo "########## rounds=$ROUNDS each arm, interleaved; start $(date '+%H:%M:%S') ##########"
  clear_stray_if_any
  for r in $(seq 1 "$ROUNDS"); do
    for arm in A B; do
      clear_stray_if_any
      if [ "$arm" = B ]; then EK="GHOSTLOCK_SETTLE_MINMS=90000;GHOSTLOCK_SETTLE_MAXMS=180000"; else EK=""; fi
      echo
      echo "--- r$r arm $arm EXTRA_KV='$EK' ---"
      EXTRA_KV="$EK" UNLOCK_PIN="${UNLOCK_PIN:-8848}" BIN="$BIN" WAIT="$WAIT" \
        bash afu-shot.sh slot1 2>&1 | tr -d '\r' \
        | grep -aE "^\[(verdict|recipe|stray|keep)\]|fatal" | tail -4
      d=$(ls -dt afu-*-slot1 2>/dev/null | head -1)
      fk=$(grep -aoE "\[settle\] firing: cpu-kwork-ji/s=[0-9]+" "$d/gl.log" 2>/dev/null | tail -1 | grep -oE "[0-9]+$")
      won=$(grep -ac "route won" "$d/gl.log" 2>/dev/null); won=${won:-0}
      ld=$(grep -ac "\[ckpt\] enforce=0 -- write LANDED" "$d/gl.log" 2>/dev/null); ld=${ld:-0}
      doo=$(grep -ac "doors open" "$d/gl.log" 2>/dev/null); doo=${doo:-0}
      oops=$(grep -ahoE "rt_mutex_adjust_prio_chain\+0x[0-9a-f]+" "$d"/ramoops.txt 2>/dev/null | tail -1)
      printf '  %-24s fire_kwork=%-4s won=%-2s landed=%-2s doors=%s | %s\n' \
        "$d" "${fk:-?}" "$won" "$ld" "$doo" "${oops:-<no oops>}"
    done
  done
  echo
  echo "########## done $(date '+%H:%M:%S') ##########"
} 2>&1 | tee "$LOG"
echo "LOGFILE=$LOG"
