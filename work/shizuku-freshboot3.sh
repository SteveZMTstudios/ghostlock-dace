#!/usr/bin/env bash
# =============================================================================
# shizuku-freshboot3.sh -- reboot, auto-unlock with the PIN, then fire AS EARLY
# as the chain allows, aiming the payload's spray at the organic post-boot
# memory window (the two archived doors-open runs sat at boot_ms 91,820/97,984).
#
# Why this shape -- everything below is measured:
#   * BFU => ShizukuProvider never instantiated => no binder => NOT_RUNNING.
#     So AFU is mandatory, and the keyguard can be dismissed FROM SHELL
#     (`input text <pin>` + ENTER), verified 2026-10-06 12:31 -- which means the
#     reboot path no longer needs a human.
#   * `am kill-all` lifts MemFree a lot (12,660 -> 389,304 kB) but the effect
#     DECAYS within ~5 s (389 MB -> 209 MB in the ~5 s to the trigger; another
#     run went 73 MB -> 10 MB), and the payload's 20 s settle gate is spent
#     inside that decay.  Hence GHOSTLOCK_SETTLE_MAXMS below.
#   * The organic post-boot state holds high memory for ~90-100 s.  That is the
#     target: unlock + start server + fire by ~70 s so the spray lands <= ~95 s.
#
# $UNLOCK_PIN comes from the ENVIRONMENT only; it is never written to disk or
# echoed.  Unset it and the script falls back to waiting for a human.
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

SETTLE_MAXMS="${SETTLE_MAXMS:-6000}"
RUN_CAP="${RUN_CAP:-150}"
BOOT_CAP="${BOOT_CAP:-240}"

sh_() { timeout 60 adb shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
up() { sh_ 'cut -d. -f1 /proc/uptime' | grep -E '^[0-9]+$' | head -1; }
boot_id() { sh_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | head -1; }
pstore_line() { sh_ "for f in /sys/fs/pstore/dmesg-ramoops-0 /sys/fs/pstore/console-ramoops-0; do grep -m1 '$1' \$f 2>/dev/null; done" | head -1; }
mem() { sh_ 'grep -m1 ^MemFree /proc/meminfo; awk "/pages free/{s+=\$3} END{printf \"zone_free=%d\", s}" /proc/zoneinfo' | tr '\n' ' '; }
is_afu() {
  [ "$(sh_ 'getprop sys.user.0.ce_available')" = "true" ] && return 0
  sh_ 'dumpsys user 2>/dev/null | grep -m1 "State:"' | grep -q RUNNING_UNLOCKED
}
unlock_once() {
  [ -n "${UNLOCK_PIN:-}" ] || return 1
  # ONE adb call.  Measured: four round trips through separate `adb shell`s cost
  # ~10-20 s on a freshly booted device (13s measured 12:3x), and that is
  # straight out of the window we are trying to hit.  The PIN is interpolated
  # into the device-side command string and is never printed.
  sh_ "input keyevent 224; sleep 1; input keyevent 82; sleep 1; wm dismiss-keyguard; sleep 1; input text ${UNLOCK_PIN}; sleep 1; input keyevent 66; sleep 2; true" >/dev/null 2>&1
  is_afu
}

echo "=============== REBOOT ==============="
adb reboot >/dev/null 2>&1
t=0; until online; do sleep 1; t=$((t + 1)); [ "$t" -gt "$BOOT_CAP" ] && { echo "no adb"; exit 3; }; done
echo "[boot] adb online at uptime=$(up)s"

# Start the Shizuku server NOW, concurrently with the boot.  It does not need
# AFU to exist as a process -- only the BINDER PUSH needs AFU, and that happens
# when our app later goes foreground (by which time the unlock below is done).
# Measured 12:3x: doing this after boot_completed cost 29 s and pushed the fire
# past the window.
HOST_LC="${TMPDIR:-/tmp}/gl_logcat_fb3.txt"
rm -f "$HOST_LC"
( timeout $((RUN_CAP + 90)) adb logcat -v time \
    -s GhostLock:V Shizuku:V ShizukuProvider:V GhostLockShizuku:V GhostLockSvc:V > "$HOST_LC" 2>&1 & )
sh_ "pm grant $PKG_APP moe.shizuku.manager.permission.API_V23 >/dev/null 2>&1; \
     d=\$(dirname \"\$(pm path $PKG_SHZ | sed s/^package://)\"); \
     for abi in arm arm64; do L=\"\$d/lib/\$abi/libshizuku.so\"; \
       [ -x \"\$L\" ] && { nohup \"\$L\" >/data/local/tmp/shizuku.start.log 2>&1 & sleep 3; echo started; break; }; done" >/dev/null &
echo "[shizuku] server launch issued at uptime=$(up)s"
t=0
while [ "$(sh_ 'getprop sys.boot_completed')" != "1" ]; do
  sleep 1; t=$((t + 1)); [ "$t" -gt "$BOOT_CAP" ] && { echo "no boot_completed"; exit 3; }
done
echo "[boot] boot_completed at uptime=$(up)s   $(mem)"

# (1) unlock -- everything downstream needs AFU.
n=0
until is_afu; do
  n=$((n + 1))
  [ "$n" -gt 4 ] && { echo "[abort] NEED-MANUAL-UNLOCK (${n} tries)"; exit 9; }
  unlock_once && break
  sleep 1
done
echo "[unlock] AFU at uptime=$(up)s (tries=$n)"
echo "[shizuku] server status: $(sh_ 'ps -A -o NAME 2>/dev/null | grep -m1 "^shizuku_server$" || echo MISSING') at uptime=$(up)s"

# (3) fire immediately.  runner_env carries the settle cap AND (being a full
#     replacement of the override string) implicitly clears any sticky route.
PRE_MTIME="$(sh_ "stat -c %Y $NATIVE_LOG 2>/dev/null")"
bi0="$(boot_id)"
echo "=============== FIRE (uptime=$(up)s, settle<=${SETTLE_MAXMS}ms) ==============="
echo "[mem] at fire: $(mem)"
sh_ "am start -n $PKG_APP/.RunActivity --ez autorun true --es route shizuku --es runner_env 'GHOSTLOCK_SETTLE_MAXMS=${SETTLE_MAXMS}'" | head -2

t=0; res="timeout"; offline=0
while [ "$t" -lt "$RUN_CAP" ]; do
  sleep 5; t=$((t + 5))
  if sh_ "grep -qE 'did not arrive within|Shizuku is not ready' $APP_LOG 2>/dev/null && echo Y" | grep -q Y; then res="NO-BINDER"; break; fi
  if ! online; then offline=1; continue; fi
  if [ "$offline" = "1" ]; then res="PANIC(reboot)"; break; fi
  bi="$(boot_id)"
  if [ -n "$bi" ] && [ "$bi" != "$bi0" ]; then res="PANIC(boot_id changed)"; break; fi
  if sh_ "grep -q 'doors open' $NATIVE_LOG 2>/dev/null && echo Y" | grep -q Y; then res="DOORS OPEN"; break; fi
done
echo "[verdict] $res (t=${t}s)"

POST_MTIME="$(sh_ "stat -c %Y $NATIVE_LOG 2>/dev/null")"
fresh=1; [ "${PRE_MTIME:-none}" = "$POST_MTIME" ] && fresh=0
echo "[fresh] native log rewritten=$fresh"
sh_ "grep -m1 -E 'startup context' $NATIVE_LOG; grep -m1 -E 'build config' $NATIVE_LOG; grep -m1 '^\[+\] state ' $NATIVE_LOG; grep -o 'reclaim: pairs=[0-9]* used=[0-9]* queued_frag_pages=[0-9]*' $NATIVE_LOG | tail -1; echo writes_landed=$(grep -c 'write LANDED' $NATIVE_LOG); grep -n -E 'settle\] firing|route won|write LANDED|doors open' $NATIVE_LOG | tail -10" 2>/dev/null | sed 's/^/  /'
echo "  panicsite: $(pstore_line 'pc : ')"
echo "  app side: $(grep -acE 'binder received' "$HOST_LC") binder-received lines"

BENCH="$ROOT/shizuku-bench.csv"
STATE_LINE="$(sh_ "grep -m1 '^\[+\] state ' $NATIVE_LOG 2>/dev/null")"
gv() { echo "$STATE_LINE" | grep -o "$1=[0-9]*" | head -1 | cut -d= -f2; }
printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,"%s"\n' \
  "$(date '+%Y-%m-%dT%H:%M:%S')" "$(sh_ "grep -o 'route=[a-z]*' $NATIVE_LOG 2>/dev/null | head -1 | cut -d= -f2")" \
  "$(gv boot_ms)" "$(gv memfree)" "$(gv memavail)" "$(gv zone_free)" "$(gv pcp_sum)" "$(gv alloc_pages_per_s)" \
  "$(sh_ "grep -o 'reclaim: pairs=[0-9]*' $NATIVE_LOG 2>/dev/null | tail -1 | cut -d= -f2")" "$res" >> "$BENCH"
echo "[bench] $(tail -1 "$BENCH")"
echo "=============== POST ==============="
t=0; until online; do sleep 5; t=$((t + 5)); [ "$t" -gt "$BOOT_CAP" ] && break; done
sh_ 'echo "  enforce=$(getenforce) locked=$(getprop ro.boot.flash.locked) uptime=$(cut -d. -f1 /proc/uptime)s"; dumpsys bluetooth_manager 2>/dev/null | grep -E "crashed|state:" | sed "s/^/  BT /"'
