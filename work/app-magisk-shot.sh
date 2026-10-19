#!/usr/bin/env bash
# app-magisk-shot.sh [RUNNER_ENV] -- ONE attempt of the APP route (Shizuku UserService,
# shell domain / uid 2000) with the Magisk handoff requested, plus a bounded observation
# window that (a) captures logcat LIVE so a panic's log survives, (b) detects the reboot by
# boot_id instead of assuming one.
#
# Why the APP route: the app's own Magisk machinery (assets/ghostlock/magisk.sh shim,
# from_app.sh assembler, assets/magisk/30.7-armeabi-v7a runtime) is wired for it, and the
# route runs in the shell domain -- the domain where session Magisk was proven to work
# (2026-10-05).  What is NOT wired (gaps measured 2026-10-09): the Shizuku route never sets
# GHOSTLOCK_HANDOFF=magisk (only ExploitService does), and extractTools plants the shim as
# `magisk.sh` while the payload looks for `$HOME_DIR/magisk`.  This driver injects the env
# via runner_env and symlinks the shim name, so the mechanism can be tested without a rebuild.
set -u
export MSYS_NO_PATHCONV=1
S="${SERIAL:--s C101X36101815}"
PIN="${UNLOCK_PIN:-8848}"
RK="${RUNNER_ENV:-GHOSTLOCK_CORE=3;GHOSTLOCK_HANDOFF=magisk;GHOSTLOCK_MAGISK_HOME=/data/adb/magisk;GHOSTLOCK_MAGISK_APPLY_POLICY=1;GHOSTLOCK_MAGISK_FROM_APP=com.topjohnwu.magisk}"
W="${WAIT:-180}"
OUT="appmagisk-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
sh_(){ timeout 30 adb $S shell "$1" 2>&1 | tr -d '\r'; }
bid(){ sh_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null'; }

echo "[1] wait boot_completed"
for i in $(seq 1 40); do [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && break; sleep 5; done
echo "    boot_completed=$(sh_ 'getprop sys.boot_completed')"

echo "[2] ensure AFU (Shizuku route needs it)"
if sh_ 'dumpsys user 2>/dev/null | grep -m1 "Unlock time"' | grep -q "<unknown>"; then
  PIN="$PIN" timeout 240 bash unlock-afu.sh >/dev/null 2>&1
fi
echo "    $(sh_ 'dumpsys user 2>/dev/null | grep -m1 "Unlock time"')"

echo "[3] ensure shizuku server"
sh_ 'ps -A -o NAME 2>/dev/null | grep shizuku_server' | grep -q shizuku_server || bash shizuku-start.sh >/dev/null 2>&1
echo "    $(sh_ 'ps -A -o PID,USER,NAME 2>/dev/null | grep shizuku_server')"

echo "[4] shim name: /data/local/tmp/magisk -> magisk.sh"
sh_ 'rm -f /data/local/tmp/magisk; ln -sf magisk.sh /data/local/tmp/magisk; ls -l /data/local/tmp/magisk' | tail -1

B0="$(bid)"; echo "[5] baseline boot=$B0"

echo "[6] fire route=shizuku runner_env='$RK'"
adb $S logcat -c >/dev/null 2>&1
sh_ 'am force-stop io.github.ghostlock.dace' >/dev/null 2>&1
sleep 2
( adb $S logcat -v threadtime > "$OUT/logcat_live.txt" 2>&1 ) &
LPID=$!
sleep 1
sh_ "am start -n io.github.ghostlock.dace/.RunActivity --es route shizuku --ez autorun true --es runner_env '$RK'" | head -2

echo "[7] observe up to ${W}s"
for i in $(seq 1 $((W/15))); do
  sleep 15
  b="$(bid)"
  if [ -z "$b" ] || [ "$b" != "$B0" ]; then echo "    PANIC/REBOOT t=$((i*15))s boot=${b:-<none>}"; break; fi
  echo "    alive t=$((i*15))s"
done
kill $LPID 2>/dev/null
cp "$OUT/logcat_live.txt" "$OUT/logcat.txt" 2>/dev/null
sh_ 'cat /data/local/tmp/.ghostlock_native.log 2>/dev/null' > "$OUT/native.log"

echo "[8] verdict"
echo "  --- payload: core / magisk / handoff / doors ---"
grep -a "google_poc_app" "$OUT/logcat.txt" 2>/dev/null | sed 's/^.*google_poc_app([^)]*): //' \
  | awk '!seen[$0]++' | grep -aiE "core .* not active|cpu pair|magisk|handoff|ksud|doors open|route done|root channel|magiskd" | head -20
echo "  --- channel artefacts ---"
sh_ 'ls -l /data/local/tmp/su /data/local/tmp/glroot.sock /data/local/tmp/glroot.info 2>&1'
sh_ 'echo "magiskd: $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd)"'
echo "OUT=$OUT"
