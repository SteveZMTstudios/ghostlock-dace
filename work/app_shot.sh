#!/usr/bin/env bash
# Drive the Wear app's exploit runner over adb and collect the evidence.
#
#   usage: ./app_shot.sh <mode> [tag]
#     mode = dry | spray | w1 | full | help
#   env:  FORCEW1=1     also pass --es forcew1 1 (re-runs W1 on an already
#                       permissive boot; without it W1 is skipped and the run
#                       looks like a failure)
#         APK=<path>    apk to install first (default: the debug build)
#         NOINSTALL=1   skip the install step
#
# Everything the child prints goes to logcat under tag GLW (see GlRunner.kt), so
# the log survives even when the app process is torn down by a kernel panic.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="${S:-C101X36101815}"
MODE="${1:?usage: app_shot.sh <mode> [tag]}"
TAG="${2:-$MODE}"
APK="${APK:-$HERE/wear/app/build/outputs/apk/debug/app-debug.apk}"
PKG=com.stevezmt.glwear

adbd() { timeout 60 adb -s "$S" "$@" 2>&1 | tr -d '\r'; }

if [ -z "${NOINSTALL:-}" ]; then
  echo "=== install ${APK##*/}"
  timeout 240 adb -s "$S" install -r -d "$APK" 2>&1 | tr -d '\r' | tail -2
fi

echo "=== state before"
adbd shell 'echo "'"$(date +%H:%M:%S)"' bootid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | cut -c1-8)"; \
            echo "enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null)"; \
            echo "uptime=$(cut -d" " -f1 /proc/uptime)"'

adbd logcat -c >/dev/null 2>&1

EXTRA=""
[ -n "${FORCEW1:-}" ] && EXTRA='--es forcew1 1'
echo "=== start mode=$MODE $EXTRA"
adbd shell "am force-stop $PKG; sleep 1; am start -n $PKG/.MainActivity --es mode $MODE $EXTRA" | tail -2

for i in $(seq 1 12); do
  sleep 10
  up=$(adbd shell 'cut -d" " -f1 /proc/uptime')
  n=$(adbd logcat -d -s GLW 2>/dev/null | wc -l | tr -d ' \r')
  echo "t=$((i*10))s glw_lines=$n uptime=$up"
done

echo "=== GLW"
adbd logcat -d -s GLW | tail -60
echo "=== SELinux denials in this window"
adbd shell "dmesg | grep -a 'avc:.*glwear' | tail -25"
echo "=== doors (app storage, needs root to read)"
adbd shell "ls -la /data/user/0/$PKG/files/ 2>&1 | head -8"
