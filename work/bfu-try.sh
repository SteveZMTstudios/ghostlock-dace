#!/usr/bin/env bash
# =============================================================================
# bfu-try.sh '<runner_env>' -- arm the BFU self-bootstrap with an EXPLICIT
# runner_env string, then run ONE armed boot and watch it.
#
# WHY THE WRAPPER.  `runner_env` is a STICKY override: RunActivity/MainActivity
# write the whole string into the app's device-protected prefs, and a run that
# does NOT pass the extra inherits the previous value forever (measured
# 2026-10-08 21:33 -- a "default arm" silently ran the other arm).  So every
# attempt goes through here and passes the extra EXPLICITLY: `''` clears it,
# anything else is the full replacement.  That is also what makes an A/B of a
# payload knob (GHOSTLOCK_MCAST_TRIPLE_OFF, GHOSTLOCK_MCAST_SHAPE, ...) possible
# WITHOUT rebuilding the APK: the app merges runner_env on top of its asset
# recipe and setenv()s the result (Jailbreak.runnerEnv -> ExploitService.prepareEnv).
#
# Self-verifying: the requested string and the app's own `runner_env override:`
# log line are both recorded, and the payload prints the knob it actually used
# (e.g. `mcast shape=... tri=...`), so an attempt cannot be mis-attributed.
#
# usage: bfu-try.sh 'GHOSTLOCK_MCAST_TRIPLE_OFF=0x18'
#        bfu-try.sh ''                      # true default
# Safety: /data only.
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG=io.github.ghostlock.dace
REV="${1-}"
WAIT="${WAIT:-300}"

sh_() { timeout 30 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb $SERIAL get-state 2>/dev/null | tr -d '\r')" = "device" ]; }

echo "=============== ARM (runner_env='$REV') ==============="
for i in $(seq 1 40); do online && break; sleep 5; done
online || { echo "[fatal] device offline"; exit 3; }

# A panic reboot brings adb back BEFORE the framework is up, and `am start`
# against a half-booted system silently does nothing (measured 03:10: arm B of
# a two-arm batch reported armed_lines=0 right after arm A panicked).  Wait for
# boot_completed, then retry the whole arm dance.
booted=0
for i in $(seq 1 40); do
  [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && { booted=1; break; }
  sleep 5
done
echo "[arm] boot_completed=$booted"

armed=0; revlog=""
for attempt in 1 2 3; do
  sh_ 'input keyevent 224' >/dev/null 2>&1; sleep 1
  sh_ "am force-stop $PKG" >/dev/null 2>&1; sleep 1
  sh_ 'logcat -c' >/dev/null 2>&1
  # `''` must be literally quoted or `am` sees --es with no value and errors.
  sh_ "am start -n $PKG/.MainActivity --ez arm true --es runner_env '$REV'" >/dev/null 2>&1
  for i in $(seq 1 8); do
    sleep 4
    lg="$(sh_ "logcat -d -s GhostLock:V 2>/dev/null | grep -aE 'armed by intent|runner_env override'")"
    armed="$(printf '%s\n' "$lg" | grep -c 'armed by intent')"
    revlog="$(printf '%s\n' "$lg" | grep -a 'runner_env override' | tail -1)"
    [ "$armed" -ge 1 ] && break
  done
  [ "$armed" -ge 1 ] && break
  echo "[arm] attempt $attempt did not arm; retrying"
  sleep 10
done
echo "[arm] armed_lines=$armed"
echo "[arm] $revlog"
if [ "$armed" -lt 1 ]; then echo "[fatal] the app did not arm"; exit 4; fi
# The app only logs an override line when the key is PRESENT; absence means the
# clear path ran, which is exactly what `''` asks for.
if [ -n "$REV" ] && [ -z "$revlog" ]; then
  echo "[fatal] asked for runner_env='$REV' but the app logged no override -- refusing"
  exit 5
fi

echo
echo "=============== ARMED BOOT ==============="
out="$(WAIT="$WAIT" bash bfu-boot-shot.sh 2>&1 | tr -d '\r' | tee /dev/stderr)"
dir="$(printf '%s\n' "$out" | sed -n 's/^\[out\] //p' | tail -1)"
if [ -n "$dir" ] && [ -d "$dir" ]; then
  { echo "requested_runner_env=<$REV>"; echo "app_log=$revlog"; } > "$dir/runner_env.txt"
  echo "[recorded] $dir/runner_env.txt"
fi
echo "[try-done] runner_env=<$REV>"
