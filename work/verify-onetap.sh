#!/usr/bin/env bash
# verify-onetap.sh -- the acceptance test for the one-tap flow.
#
# ONE user action (the app's normal run) must carry all the way through:
#   exploit -> root window -> Magisk session (daemon + su + modules)
#
# Reboot first, so the Magisk session observed at the end cannot be a leftover
# from an earlier attempt: /debug_ramdisk and magiskd are per-boot.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
PIN="${UNLOCK_PIN:-8848}"
PKG=io.github.ghostlock.dace

sh_() { timeout 40 adb $SER shell "$1" 2>&1 | tr -d '\r'; }

echo "===== 0. pre-flight: what the OLD boot has (must not be the thing we observe) ====="
sh_ 'echo "boot_id=$(cat /proc/sys/kernel/random/boot_id)"; echo "magiskd=$(ps -A -o NAME 2>/dev/null | grep -c magiskd)"; echo "magisk_v=$(/debug_ramdisk/magisk -v 2>&1)"'

echo "===== 1. reboot (clears the Magisk session; /debug_ramdisk is per-boot) ====="
OLD="$(sh_ 'cat /proc/sys/kernel/random/boot_id')"
timeout 60 adb $SER reboot >/dev/null 2>&1
for i in $(seq 1 60); do
  B="$(sh_ 'getprop sys.boot_completed')"
  NEW="$(sh_ 'cat /proc/sys/kernel/random/boot_id')"
  if [ "$B" = "1" ] && [ -n "$NEW" ] && [ "$NEW" != "$OLD" ]; then break; fi
  sleep 5
done
echo "boot_id: $OLD -> $NEW"
# unlock (the delivery premise is AFU: Shizuku AND a decrypted /data)
for i in $(seq 1 24); do
  [ "$(sh_ "dumpsys user 2>/dev/null | grep -m1 'Unlock time'")" != "Unlock time: <unknown>" ] && \
    sh_ "dumpsys user 2>/dev/null | grep -m1 'Unlock time'" | grep -q '[0-9]' && break
  sh_ 'input keyevent 224' >/dev/null 2>&1; sleep 1
  sh_ 'input keyevent 82' >/dev/null 2>&1; sleep 1
  sh_ 'wm dismiss-keyguard' >/dev/null 2>&1; sleep 1
  sh_ "input text $PIN" >/dev/null 2>&1; sleep 1
  sh_ 'input keyevent 66' >/dev/null 2>&1
  sleep 4
done
echo "[afu] $(sh_ "dumpsys user 2>/dev/null | grep -m1 'Unlock time'")"
echo "[fresh boot] magiskd=$(sh_ 'ps -A -o NAME 2>/dev/null | grep -c magiskd')  magisk_v=$(sh_ '/debug_ramdisk/magisk -v 2>&1')"

echo "===== 2. install the current build ====="
adb $SER install -r GhostLockApp/app/build/outputs/apk/debug/app-debug.apk 2>&1 | tail -2
echo "[apk mtime] $(stat -c '%y' GhostLockApp/app/build/outputs/apk/debug/app-debug.apk | cut -c1-19)"

echo "===== 3. Shizuku server (the transport the delivery route needs) ====="
bash shizuku-start.sh >/dev/null 2>&1
echo "[shizuku] $(sh_ "ps -A -o NAME,USER 2>/dev/null | grep shizuku_server | head -1")"

echo "===== 4. THE ONE TAP (app -> Shizuku -> payload; Magisk must follow) ====="
# Clear the artefacts the verdict is read from, so a STALE file cannot be
# mistaken for this run's evidence.  Measured 2026-10-12 15:42: the handoff
# transcript from an earlier boot was still in /data/local/tmp and read as if
# this attempt had produced it.
sh_ 'rm -f /data/local/tmp/magisk-handoff.log /data/local/tmp/magisk-deploy.log \
     /data/local/tmp/.ghostlock_native.log /data/local/tmp/jailbreak/payload.log' >/dev/null 2>&1
adb $SER logcat -c >/dev/null 2>&1
UNLOCK_PIN="$PIN" WAIT=300 bash app-shot-afu.sh f0 2>&1 | grep -aE '^\[verdict\]|^\[out\]|^\[asset\]|^\[shizuku\]|^\[after ' | tail -8

OUT="$(ls -dt appshot-f0-* 2>/dev/null | head -1)"
echo "run dir: $OUT"
echo "--- waiting up to 150 s for the async handoff (it fires on the doors line) ---"
for i in $(seq 1 30); do
  if sh_ 'ps -A -o NAME 2>/dev/null | grep -q magiskd'; then echo "[wait] magiskd is up after ${i}x5s"; break; fi
  sleep 5
done
echo "--- doors / handoff lines from the app's own log ---"
grep -aiE 'doors open|summoning the Magisk|magisk handoff|\[m\] |magisk-up|magisk-failed|staged ' "$OUT/native.log" 2>/dev/null | tail -30
echo "--- logcat: the handoff ---"
timeout 20 adb $SER logcat -d -s GhostLock 2>/dev/null | tr -d '\r' | grep -aiE 'handoff|staged |magisk-up|root window open|sessionUp' | tail -20

echo
echo "===== 5. OUTSIDE VERDICT (independent of the app's own reporting) ====="
echo "magiskd   : $(sh_ 'ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr "\n" "|"')"
echo "magisk -v : $(sh_ '/debug_ramdisk/magisk -v 2>&1')"
echo "su -c id  : $(sh_ 'su -c "id" 2>&1 | head -1')"
echo "magisk su : $(sh_ '/debug_ramdisk/magisk su -c "id" 2>&1 | head -1')"
echo "inodes    : $(sh_ 'stat -c "%n=%i" /debug_ramdisk/magisk /product/bin/magisk /product/bin/su 2>&1 | tr "\n" " "')"
echo "--- handoff transcript (device) ---"
sh_ 'for h in /data/local/tmp /data/local/tmp/glh; do [ -f "$h/magisk-handoff.log" ] && { echo "== $h =="; tail -30 "$h/magisk-handoff.log"; }; done' 2>&1 | tail -40
echo
echo "--- logcat (tag GhostLock) ---"
timeout 20 adb $SER logcat -d -s GhostLock 2>/dev/null | tr -d '\r' | grep -aiE 'handoff|magisk|root-probe|stage' | tail -20
echo "--- did the payload process ever exit?  (the doors-open path does NOT wait for it) ---"
timeout 20 adb $SER logcat -d -s GhostLock 2>/dev/null | tr -d '\r' | grep -aE 'payload exited code|finished rc=' | tail -4

echo
echo "===== 6. RE-TAPPABILITY (the service must not stay busy forever) ====="
echo "waiting up to 180 s for <b> payload exited code= ..."
tok=0
for i in $(seq 1 36); do
  line="$(timeout 20 adb $SER logcat -d -s GhostLock 2>/dev/null | tr -d '\r' | grep -aE 'payload exited code=' | tail -1)"
  if [ -n "$line" ]; then echo "RELEASED: $line"; tok=1; break; fi
  sleep 5
done
[ "$tok" = "0" ] && echo "NOT RELEASED within 180 s -- a second tap would still be refused"
echo "===== done ====="
