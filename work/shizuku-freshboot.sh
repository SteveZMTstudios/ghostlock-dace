#!/usr/bin/env bash
# =============================================================================
# shizuku-freshboot.sh -- fire the Shizuku chain INSIDE the post-boot window.
#
# Why this exists: the archive splits on DEVICE STATE, not on launcher.
#   doors open: boot_ms 91,820 / 97,984  memfree 237/240 MB
#   W1 miss   : boot_ms 4,112,528 / 1,253,938 / 59,688,941  memfree 25/19/22 MB
# The two adb-route successes fired ~90-100 s after boot; the misses fired on a
# long-running device.  shizuku-run.sh does NOT align to boot (it fires whenever
# you call it), and its PRE (wait_online -> ensure_shizuku) can spend >10 s before
# the app even starts.  This driver reboots, tight-polls, and fires with the
# shortest chain we can justify, so the payload lands in the good window.
#
# It answers ONE question: does the Shizuku launcher land W1 when the device is
# fresh?  If yes, the launcher is exonerated and the only lever is fire timing.
#
# Safety: touches only /data (workdir /data/local/tmp).  A panic just reboots the
# watch.  No partition is ever written.
# =============================================================================
set -u
ROOT="$(cd "$(dirname "$0")" && pwd)"
export MSYS_NO_PATHCONV=1
export ANDROID_SERIAL="${ANDROID_SERIAL:-C101X36101815}"
PKG_APP=io.github.ghostlock.dace
PKG_SHZ=moe.shizuku.privileged.api
NATIVE_LOG=/data/local/tmp/.ghostlock_native.log
APP_LOG=/data/user_de/0/io.github.ghostlock.dace/files/jailbreak/payload.log

RUN_CAP="${RUN_CAP:-150}"
BOOT_CAP="${BOOT_CAP:-240}"
DRY=0
[ "${1:-}" = "--dry" ] && DRY=1

sh_() { timeout 60 adb shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
up() { sh_ 'cut -d. -f1 /proc/uptime' | grep -E '^[0-9]+$' | head -1; }
boot_id() { sh_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | head -1; }
pstore_line() { sh_ "for f in /sys/fs/pstore/dmesg-ramoops-0 /sys/fs/pstore/console-ramoops-0; do grep -m1 '$1' \$f 2>/dev/null; done" | head -1; }
health() {
  sh_ 'echo "  enforce=$(getenforce) locked=$(getprop ro.boot.flash.locked)"; echo "  uptime=$(cut -d" " -f1 /proc/uptime)s boot=$(cat /proc/sys/kernel/random/boot_id | cut -c1-8)"; dumpsys bluetooth_manager 2>/dev/null | grep -E "crashed|state:" | sed "s/^/  BT /"'
}

echo "=============== REBOOT ==============="
adb reboot >/dev/null 2>&1
t=0
until online; do sleep 1; t=$((t + 1)); [ "$t" -gt "$BOOT_CAP" ] && { echo "no adb after ${t}s"; exit 3; }; done
echo "[boot] adb online  (host waited ${t}s; device uptime=$(up)s)"
t=0
while [ "$(sh_ 'getprop sys.boot_completed')" != "1" ]; do
  sleep 1; t=$((t + 1)); [ "$t" -gt "$BOOT_CAP" ] && { echo "[boot] boot_completed never set"; exit 3; }
done
echo "[boot] boot_completed (waited ${t}s more; device uptime=$(up)s)"
echo "[boot] $(sh_ 'grep -E "^(MemFree|MemAvailable):" /proc/meminfo | tr "\n" " "')"
echo "[boot] ce_available=$(sh_ 'getprop sys.user.0.ce_available')  user=$(sh_ 'dumpsys user 2>/dev/null | grep -m1 -A1 "UserInfo{0"')"
echo "[boot] keyguard=$(sh_ 'dumpsys window 2>/dev/null | grep -m1 -E "mDreamingLockscreen|mShowingLockscreen|KeyguardShowing"')"

HOST_LC="${TMPDIR:-/tmp}/gl_logcat_fb.txt"
rm -f "$HOST_LC"
( timeout $((RUN_CAP + 30)) adb logcat -v time \
    -s GhostLock:V Shizuku:V ShizukuProvider:V GhostLockShizuku:V GhostLockSvc:V \
    > "$HOST_LC" 2>&1 & )

echo "=============== SHIZUKU ==============="
sh_ "pm grant $PKG_APP moe.shizuku.manager.permission.API_V23" >/dev/null
# After a reboot there is no server; still kill defensively (by pid, never pkill -f).
sh_ 'for p in $(ps -A -o PID,NAME 2>/dev/null | grep -E "^ *[0-9]+ shizuku_serv" | awk "{print \$1}"); do kill "$p"; done; true' >/dev/null
apk="$(sh_ "pm path $PKG_SHZ" | sed 's/^package://' | head -1)"
dir="$(dirname "$apk")"
lib=""
for abi in arm arm64; do
  if sh_ "test -x $dir/lib/$abi/libshizuku.so && echo Y" | grep -q Y; then lib="$dir/lib/$abi/libshizuku.so"; break; fi
done
[ -n "$lib" ] || { echo "[shizuku] starter libshizuku.so not found"; exit 2; }
sh_ "nohup $lib >/data/local/tmp/shizuku.start.log 2>&1 & sleep 3; tail -2 /data/local/tmp/shizuku.start.log" | sed 's/^/[shizuku] /'
sh_ 'ps -A -o PID,USER,NAME 2>/dev/null | grep shizuku_server' | sed 's/^/[shizuku] /'

echo "=============== FIRE (uptime=$(up)s) ==============="
# NO force-stop on purpose: a fresh boot has no stale instance, and the force-stop
# + 5 s warm-up + second start is ~10 s of the window we are trying to hit.  The
# app's own binder wait (20 s) absorbs the push latency instead.
extra=""
[ "$DRY" = "1" ] && extra="--ez dryrun true"
[ -n "${ROUTE:-}" ] && extra="$extra --es runner_env GHOSTLOCK_ROUTE=$ROUTE"
bi0="$(boot_id)"
sh_ "am start -n $PKG_APP/.RunActivity --ez autorun true --es route shizuku $extra" | head -2
echo "[fire] uptime after trigger = $(up)s"

t=0; res="timeout"; offline=0
while [ "$t" -lt "$RUN_CAP" ]; do
  sleep 5; t=$((t + 5))
  if sh_ "grep -qE 'did not arrive within|Shizuku is not ready' $APP_LOG 2>/dev/null && echo Y" | grep -q Y; then
    res="NO-BINDER"; break
  fi
  if ! online; then offline=1; echo "  [t=${t}s] device offline (panic reboot in progress)"; continue; fi
  if [ "$offline" = "1" ]; then res="PANIC(reboot)  $(pstore_line 'Comm: ')  pc=$(pstore_line 'pc : ')"; break; fi
  bi="$(boot_id)"
  if [ -n "$bi" ] && [ "$bi" != "$bi0" ]; then res="PANIC(boot_id changed)  $(pstore_line 'Comm: ')"; break; fi
  if sh_ "grep -q 'doors open' $NATIVE_LOG 2>/dev/null && echo Y" | grep -q Y; then res="DOORS OPEN"; break; fi
  if [ "$DRY" = "1" ] && sh_ "grep -q 'dry-run: target recognised' $NATIVE_LOG 2>/dev/null && echo Y" | grep -q Y; then res="DRY-OK"; break; fi
done
echo "[verdict] $res  (t=${t}s)"

echo
echo "--- the two lines that decide 'same elf / same domain' ---"
sh_ "grep -m1 -E 'startup context' $NATIVE_LOG 2>/dev/null; grep -m1 -E 'startup limits' $NATIVE_LOG 2>/dev/null; grep -m1 -E 'build config' $NATIVE_LOG 2>/dev/null" | sed 's/^/  /'
echo "--- device state at fire (this is the variable under test) ---"
STATE_LINE="$(sh_ "grep -m1 '^\[+\] state ' $NATIVE_LOG 2>/dev/null")"
echo "  $STATE_LINE"
echo "--- reclaim geometry ---"
echo "  $(sh_ "grep -o 'reclaim: pairs=[0-9]* used=[0-9]* queued_frag_pages=[0-9]*' $NATIVE_LOG 2>/dev/null | tail -1")"
echo "--- W1 walk outcome ---"
sh_ "grep -n -E 'settle\] firing|offsets matched|spray\] payload ready|prepare_kernel_page ok|mcast route (won|enter|done)|tcp route (won|enter|done)|write LANDED|doors open|FAULT|panic' $NATIVE_LOG 2>/dev/null | tail -18" | sed 's/^/  /'
echo "--- payload tail ---"
sh_ "tail -6 $NATIVE_LOG 2>/dev/null" | sed 's/^/  /'
echo "--- app side (host logcat) ---"
grep -E "GhostLock\(|GhostLockShizuku|provider is null|Shizuku UserService connected" "$HOST_LC" 2>/dev/null | tail -10 | sed 's/^/  /'

BENCH="$ROOT/shizuku-bench.csv"
[ -f "$BENCH" ] || echo "ts,route,boot_ms,memfree_kB,memavail_kB,zone_free,pcp_sum,alloc_pages_per_s,reclaim_pairs,outcome" > "$BENCH"
gv() { echo "$STATE_LINE" | grep -o "$1=[0-9]*" | head -1 | cut -d= -f2; }
ROUTE_OBS="$(sh_ "grep -o 'route=[a-z]*' $NATIVE_LOG 2>/dev/null | head -1 | cut -d= -f2")"
PAIRS_OBS="$(sh_ "grep -o 'reclaim: pairs=[0-9]*' $NATIVE_LOG 2>/dev/null | tail -1 | cut -d= -f2")"
printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,"%s"\n' \
  "$(date '+%Y-%m-%dT%H:%M:%S')" "${ROUTE_OBS:-?}" "$(gv boot_ms)" "$(gv memfree)" "$(gv memavail)" \
  "$(gv zone_free)" "$(gv pcp_sum)" "$(gv alloc_pages_per_s)" "${PAIRS_OBS:-?}" "$res" >> "$BENCH"
echo "[bench] -> $BENCH"; tail -2 "$BENCH" | sed 's/^/  /'

echo
echo "=============== POST ==============="
t=0; until online; do sleep 5; t=$((t + 5)); [ "$t" -gt "$BOOT_CAP" ] && break; done
health
