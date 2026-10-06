#!/usr/bin/env bash
# =============================================================================
# shizuku-freshboot2.sh -- fire the Shizuku chain INSIDE the post-boot window.
#
# v1 (work/shizuku-freshboot.sh, 2026-10-06 09:0x) answered "no", but for a
# legible reason: it spent 58 s on adb round-trips between boot_completed and the
# trigger, so the payload's own startup context printed boot_ms=145,189 -- and by
# then MemFree had already fallen from 185 MB (measured at uptime 51 s) to
# 19,700 kB, i.e. the failure regime.  The two archived doors-open runs sit at
# boot_ms 91,820 / 97,984 with MemFree 237/240 MB.
#
# v2 therefore:
#   (a) starts the Shizuku server the moment adbd answers -- BEFORE
#       boot_completed, concurrent with the boot;
#   (b) collapses everything else into ONE adb call;
#   (c) fires `am start` the instant sys.boot_completed flips;
#   (d) ALWAYS passes `--es runner_env`, so a stale override cannot survive.
#
# LANDMINE this also fixes: Jailbreak.runnerEnv() == recipe(ctx) +
# runnerEnvOverrides(ctx), and Kotlin `Map + Map` lets the RIGHT side win; the
# override is persisted to SharedPreferences by setRunnerEnvOverrides().  So a
# single earlier `--es runner_env GHOSTLOCK_ROUTE=tcp` silently reconfigured
# EVERY later run -- which is why the v1 run printed `route=tcp` with a recipe
# that contains no GHOSTLOCK_ROUTE line at all.
#
# Safety: /data only.  A panic just reboots the watch; no partition is written.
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
ROUTE_OVERRIDE="${ROUTE_OVERRIDE-}"   # "" = clear sticky override (recipe default)
DRY=0
[ "${1:-}" = "--dry" ] && DRY=1

sh_() { timeout 60 adb shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
up() { sh_ 'cut -d. -f1 /proc/uptime' | grep -E '^[0-9]+$' | head -1; }
boot_id() { sh_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | head -1; }
pstore_line() { sh_ "for f in /sys/fs/pstore/dmesg-ramoops-0 /sys/fs/pstore/console-ramoops-0; do grep -m1 '$1' \$f 2>/dev/null; done" | head -1; }
health() { sh_ 'echo "  enforce=$(getenforce) locked=$(getprop ro.boot.flash.locked)"; echo "  uptime=$(cut -d" " -f1 /proc/uptime)s boot=$(cat /proc/sys/kernel/random/boot_id | cut -c1-8)"; dumpsys bluetooth_manager 2>/dev/null | grep -E "crashed|state:" | sed "s/^/  BT /"'; }

echo "=============== REBOOT ==============="
adb reboot >/dev/null 2>&1
t=0
until online; do sleep 1; t=$((t + 1)); [ "$t" -gt "$BOOT_CAP" ] && { echo "no adb after ${t}s"; exit 3; }; done
echo "[boot] adb online at device uptime=$(up)s"

# (a) logcat capture + Shizuku server NOW, concurrently with the boot.
HOST_LC="${TMPDIR:-/tmp}/gl_logcat_fb2.txt"
rm -f "$HOST_LC"
( timeout $((RUN_CAP + 60)) adb logcat -v time \
    -s GhostLock:V Shizuku:V ShizukuProvider:V GhostLockShizuku:V GhostLockSvc:V \
    > "$HOST_LC" 2>&1 & )
sh_ "pm grant $PKG_APP moe.shizuku.manager.permission.API_V23 >/dev/null 2>&1; \
     d=\$(dirname \"\$(pm path $PKG_SHZ | sed s/^package://)\"); \
     for abi in arm arm64; do L=\"\$d/lib/\$abi/libshizuku.so\"; \
       [ -x \"\$L\" ] && { nohup \"\$L\" >/data/local/tmp/shizuku.start.log 2>&1 & echo \"started \$L\"; break; }; done" \
  | sed 's/^/[shizuku] /'
echo "[shizuku] launch issued at device uptime=$(up)s"

# (b) tight-poll boot_completed, 1 s granularity.
t=0
while [ "$(sh_ 'getprop sys.boot_completed')" != "1" ]; do
  sleep 1; t=$((t + 1)); [ "$t" -gt "$BOOT_CAP" ] && { echo "[boot] boot_completed never set"; exit 3; }
done
echo "[boot] boot_completed at device uptime=$(up)s   $(sh_ 'grep -m1 ^MemFree /proc/meminfo')"
echo "[boot] keyguard=$(sh_ 'dumpsys window 2>/dev/null | grep -m1 -oE "mDreamingLockscreen=[a-z]+"')  ce_available=$(sh_ 'getprop sys.user.0.ce_available')"

# (c) fire IMMEDIATELY -- one call, no force-stop, no warm-up round trip.
echo "=============== FIRE (uptime=$(up)s) ==============="
extra=""
[ "$DRY" = "1" ] && extra="$extra --ez dryrun true"
# ALWAYS pass runner_env so a stale override cannot survive.  The empty form needs
# literal quotes, otherwise `am` sees `--es runner_env` with no value and errors.
if [ -n "$ROUTE_OVERRIDE" ]; then
  extra="$extra --es runner_env GHOSTLOCK_ROUTE=$ROUTE_OVERRIDE"
else
  extra="$extra --es runner_env ''"
fi
bi0="$(boot_id)"
# The native log is truncated by the UserService only when it actually SPAWNS the
# payload.  If the chain dies before that, the previous run's log is still there
# and looks exactly like "this run ran and failed" -- measured 2026-10-06 12:0x,
# when a NO-BINDER run was reported with the previous run's `startup context`.
# So fingerprint it BEFORE firing and refuse to read it afterwards unless it moved.
PRE_MTIME="$(sh_ "stat -c %Y $NATIVE_LOG 2>/dev/null")"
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
POST_MTIME="$(sh_ "stat -c %Y $NATIVE_LOG 2>/dev/null")"
if [ -z "$POST_MTIME" ]; then
  echo "!! no native log on device at all -> the payload never spawned"
elif [ "${PRE_MTIME:-none}" = "$POST_MTIME" ]; then
  echo "!! THE NATIVE LOG WAS NOT REWRITTEN (mtime $POST_MTIME unchanged) -> the payload"
  echo "!! NEVER SPAWNED.  Everything printed below is the PREVIOUS run's evidence;"
  echo "!! the real verdict is in the app-side block (NO-BINDER / Shizuku not ready)."
fi
echo "--- same elf / same domain? ---"
sh_ "grep -m1 -E 'startup context' $NATIVE_LOG; grep -m1 -E 'startup limits' $NATIVE_LOG; grep -m1 -E 'build config' $NATIVE_LOG" 2>/dev/null | sed 's/^/  /'
STATE_LINE="$(sh_ "grep -m1 '^\[+\] state ' $NATIVE_LOG 2>/dev/null")"
echo "--- device state at fire (the variable under test) ---"
echo "  $STATE_LINE"
echo "--- reclaim geometry / route ---"
echo "  $(sh_ "grep -o 'reclaim: pairs=[0-9]* used=[0-9]* queued_frag_pages=[0-9]*' $NATIVE_LOG 2>/dev/null | tail -1")"
sh_ "grep -n -E 'settle\] firing|offsets matched|prepare_kernel_page ok|route won|route enter|route done|write LANDED|doors open|FAULT|panic' $NATIVE_LOG 2>/dev/null | tail -14" | sed 's/^/  /'
echo "--- payload tail ---"
sh_ "tail -5 $NATIVE_LOG 2>/dev/null" | sed 's/^/  /'
echo "--- app side (host logcat) ---"
grep -E "runner_env override|GhostLock\(|GhostLockShizuku|provider is null" "$HOST_LC" 2>/dev/null | tail -8 | sed 's/^/  /'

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
