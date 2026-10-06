#!/usr/bin/env bash
# =============================================================================
# shizuku-run.sh -- one jailbreak run through the SHIZUKU route (shell domain),
# driven entirely from adb.  No touch on the watch.
#
#   bash shizuku-run.sh --dry     # zero kernel writes (plumbing check)
#   bash shizuku-run.sh           # full chain (W1 -> W2 ...), may panic-reboot
#
# Why this route: Shizuku's UserService is uid 2000 in u:r:shell:s0, where
# Seccomp=0 -- so W3 (the seccomp-lifting write, 0/59 on the app route) does not
# exist, and neither do the phantom-process limiter, the mcast INTERNET
# requirement, or the BFU/background-activity contortions.
#
# Evidence priority after a run: the payload's own log in /data/local/tmp
# survives a panic reboot; logcat does not.
# =============================================================================
set -u
ROOT="$(cd "$(dirname "$0")" && pwd)"
export MSYS_NO_PATHCONV=1
export ANDROID_SERIAL="${ANDROID_SERIAL:-C101X36101815}"
PKG_APP=io.github.ghostlock.dace
PKG_SHZ=moe.shizuku.privileged.api
NATIVE_LOG=/data/local/tmp/.ghostlock_native.log
# The app's own log.  NOTE: it is NOT readable from `adb shell` -- SELinux denies
# shell -> app_data_file even with mode 644 (measured 2026-10-06 00:13), so these
# paths are recorded for reference only; app-side evidence comes from HOST_LC.
APP_LOG=/data/user_de/0/io.github.ghostlock.dace/files/jailbreak/payload.log
APP_STATUS=/data/user_de/0/io.github.ghostlock.dace/files/jailbreak/status

DRY=0
[ "${1:-}" = "--dry" ] && DRY=1
# Wall-clock cap for one run.  Measured timings: payload starts ~25 s after the
# trigger, dry-run completes ~50 s, a full chain either reaches "doors open"
# ~90 s or panics ~50-70 s.  150 s is generous; 300 s just made failures slow.
RUN_CAP="${RUN_CAP:-150}"

sh_() { timeout 60 adb shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 10 adb get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
boot_id() { sh_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | head -1; }
# A pstore field, from whichever ramoops file has it.  Empty when unreadable.
pstore_line() { sh_ "for f in /sys/fs/pstore/dmesg-ramoops-0 /sys/fs/pstore/console-ramoops-0; do grep -m1 '$1' \$f 2>/dev/null; done" | head -1; }

health() {
  sh_ 'echo "  enforce=$(getenforce) checkreqprot=$(cat /sys/fs/selinux/checkreqprot) locked=$(getprop ro.boot.flash.locked)"; echo "  uptime=$(cut -d" " -f1 /proc/uptime)s boot=$(cat /proc/sys/kernel/random/boot_id | cut -c1-8) bootreason=$(getprop ro.boot.bootreason)"; dumpsys bluetooth_manager 2>/dev/null | sed "s/^/  BT /" | grep -E "crashed|state:"; echo "  procs=$(ps -A -o NAME 2>/dev/null | grep -cE "^(system_server|zygote)$")"'
}

wait_online() {
  local n=0
  while [ "$n" -lt 90 ]; do
    online && return 0
    sleep 5; n=$((n + 1))
  done
  return 1
}

ensure_shizuku() {
  # The runtime permission is `dangerous`, so adb can grant it -- no watch tap.
  # Grant BEFORE (re)starting the server: the server scans authorized packages at
  # startup and writes /data/user_de/0/com.android.shell/shizuku.json from what it
  # finds (ShizukuConfigManager.updateLocked -> FLAG_ALLOWED), so the flag is
  # freshest when the grant comes first.
  sh_ "pm grant $PKG_APP moe.shizuku.manager.permission.API_V23" >/dev/null
  echo "[shizuku] perm: $(sh_ "dumpsys package $PKG_APP 2>/dev/null | grep -m1 'manager.permission.API_V23:'")"

  # ALWAYS restart from the adb starter -- never "reuse" whatever is running.
  # Measured 2026-10-05 23:29: a shizuku_server that appeared on its own after a
  # panic reboot was NOT reachable from our app (ping=false, uid=-1, and the
  # server logged "provider is null io.github.ghostlock.dace.shizuku"), so the
  # runner reported NOT_RUNNING.  Killing it and starting via the starter made
  # the SAME apk work.  ~6 s, and it removes a whole class of ambiguity.
  sh_ 'for p in $(ps -A -o PID,NAME 2>/dev/null | grep -E "^ *[0-9]+ shizuku_serv" | awk "{print \$1}"); do kill "$p"; done; true' >/dev/null
  sleep 1

  local apk dir lib abi
  apk="$(sh_ "pm path $PKG_SHZ" | sed 's/^package://' | head -1)"
  dir="$(dirname "$apk")"
  for abi in arm arm64; do
    if sh_ "test -x $dir/lib/$abi/libshizuku.so && echo Y" | grep -q Y; then
      lib="$dir/lib/$abi/libshizuku.so"; break
    fi
  done
  if [ -z "${lib:-}" ]; then echo "[shizuku] starter libshizuku.so not found under $dir/lib"; return 1; fi
  echo "[shizuku] starting: $lib"
  sh_ "nohup $lib >/data/local/tmp/shizuku.start.log 2>&1 & sleep 6; tail -3 /data/local/tmp/shizuku.start.log"
  sh_ 'ps -A -o PID,USER,NAME 2>/dev/null | grep shizuku_server' | sed 's/^/[shizuku] /'
}

# Recipe drift gate.  The app only TRANSPORTS the canonical recipe
# (work/recipe/dace-5.15.144.env) as assets/ghostlock/recipe.env; it must never
# carry a hand-added key of its own.  Measured 2026-10-06 00:2x: the asset had a
# hand-injected `GHOSTLOCK_PAIRS=8`, and the Shizuku route fed exactly that into
# the payload -- reclaim_pairs=8 => 208 frag pages, versus the 1040 order-2 blocks
# the presteal burst releases.  core/util.c:96 says 48 (~1248 pages) is what makes
# the sweep exhaustive instead of lucky, and the two archived runs that reached
# "doors open" both logged `reclaim: pairs=48 used=48 queued_frag_pages=1248`.
recipe_gate() {
  local canon="$ROOT/recipe/dace-5.15.144.env"
  local asset="$ROOT/GhostLockApp/app/src/main/assets/ghostlock/recipe.env"
  local d
  d="$(diff <(grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$canon" | sort) \
           <(grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$asset" | sort) || true)"
  if [ -n "$d" ]; then
    echo "[recipe] !! the app asset DIFFERS from the canonical recipe:"
    echo "$d" | sed 's/^/  /'
    echo "[recipe]    fix:  bash recipe/sync.sh  && rebuild the APK"
  else
    echo "[recipe] asset == canonical recipe (no drift)"
  fi
  echo "[recipe] $(grep -E '^GHOSTLOCK_PAIRS=' "$asset" 2>/dev/null \
        || echo 'GHOSTLOCK_PAIRS unset -> payload default 48 (correct)')"
}

evidence() {
  echo "--- resource state (the candidate correlate -- see note in PRE) ---"
  STATE_LINE="$(sh_ "grep -m1 '^\[+\] state ' $NATIVE_LOG 2>/dev/null")"
  echo "  $STATE_LINE"
  echo "--- reclaim geometry (a small pool is the known way to miss W1) ---"
  echo "  observed: $(sh_ "grep -o 'reclaim: pairs=[0-9]* used=[0-9]* queued_frag_pages=[0-9]*' $NATIVE_LOG 2>/dev/null | tail -1")"
  echo "  (expect pairs=48 / queued_frag_pages=1248; 8/208 = the recipe drift)"
  echo "--- app side (tag-filtered host logcat; the app's own files are NOT"
  echo "    shell-readable: SELinux denies shell -> app_data_file, measured 00:13) ---"
  grep -E "GhostLock\(|provider is null|binder received|Shizuku" "$HOST_LC" 2>/dev/null | tail -20
  echo "--- payload log ($NATIVE_LOG, survives a panic) ---"
  sh_ "grep -n -E 'startup context|startup limits|settle\] firing|offsets matched|write LANDED|child uid|doors open|W2 witness|walk#|FAULT|panic' $NATIVE_LOG 2>/dev/null | tail -25"
  echo "  ...(tail)---"
  sh_ "tail -12 $NATIVE_LOG 2>/dev/null"
}

echo "=============== PRE ==============="
wait_online || { echo "device never came online"; exit 3; }
recipe_gate
health
ensure_shizuku || exit 2

echo
echo "=============== RUN (dry=$DRY) ==============="
# Optional: try to restore the memory state the two archived successes had
# (memfree 226-237 MB).  TRIM=1 kills background processes first.  This is a
# controlled variable, not "quiet": Android keeps memfree low by design, but the
# exploit's reclaim works on the buddy/PCP order-2 pool, and the correlation we
# have is memfree/zone_free.
if [ "${TRIM:-0}" = "1" ]; then
  echo "[trim] am kill-all"; sh_ 'am kill-all' >/dev/null 2>&1
  sleep 5
  echo "[trim] $(sh_ 'grep -E "^(MemFree|MemAvailable|Cached):" /proc/meminfo | tr "\n" " "')"
fi
sh_ 'logcat -b all -c 2>/dev/null; true' >/dev/null
# Mirror logcat to the HOST while we wait: the device buffer rotates long before
# the cap is up (measured 2026-10-05 23:5x), which otherwise loses the only
# app-side evidence of why a run refused to start.
HOST_LC="${TMPDIR:-/tmp}/gl_logcat.txt"
rm -f "$HOST_LC"
# Filtered: a full `logcat` stream is itself device load, and the payload's
# settle gate measures device churn.
( timeout $((RUN_CAP + 30)) adb logcat -v time \
    -s GhostLock:V Shizuku:V ShizukuService:V ShizukuProvider:V Service:V \
    > "$HOST_LC" 2>&1 & )
bi0="$(boot_id)"
# RunActivity is singleTask: force-stop so the trigger goes through onCreate and
# a stale instance cannot swallow it.  (onNewIntent is handled too, but a fresh
# process is the deterministic path.)
#
# Then WARM UP first.  The server pushes the binder from its ProcessObserver on a
# foreground transition; if that transition happens before our ShizukuProvider
# exists, the push is lost ("provider is null <pkg>.shizuku", 3 quick tries, no
# further retry -- measured 2026-10-05 23:56).  Starting RunActivity WITHOUT
# autorun brings the process AND the provider up (then the autorun start is a
# second transition, by which time the provider is definitely there).
#
# NOTE: warm up with RunActivity, NOT MainActivity.  Not because of "quiet" --
# the payload's settle gate is bounded (it fires at its 20 s cap regardless, and
# the shell route deliberately does not depend on a calm device) -- but because
# MainActivity runs a continuous `logcat` pump, which rotates the device log
# buffer and cost us a whole run's app-side evidence.
sh_ "am force-stop $PKG_APP" >/dev/null
extra=""
[ "$DRY" = "1" ] && extra="--ez dryrun true"
# ROUTE=<multicast|tcp|pselect>  -- runtime recipe override (no rebuild).
# Why this matters: our port has all three carriers, but the dace offsets entry
# carries mcast_waiter_off, so multicast is the DEFAULT -- and upstream forces
# `w1_attempts = 1` for multicast ("a non-resident multicast write cannot safely
# retry a missed W1", cve_2026_43499_backend.cpp).  TcpPolicy is the one with
# allows_fallback = true.  The archive's 67% W1-landing rate vs upstream's ~95%
# is the gap this is meant to explain.
[ -n "${ROUTE:-}" ] && extra="$extra --es runner_env GHOSTLOCK_ROUTE=$ROUTE"
sh_ "am start -n $PKG_APP/.RunActivity" >/dev/null
sleep 5
sh_ "am start -n $PKG_APP/.RunActivity --ez autorun true --es route shizuku $extra" | head -2

t=0; res="timeout"; offline=0
while [ "$t" -lt "$RUN_CAP" ]; do
  sleep 5; t=$((t + 5))

  # Fail fast when the app itself says it could not start (binder race etc.),
  # instead of sitting out the whole cap.  Read the app's own log, not logcat.
  if sh_ "grep -qE 'did not arrive within|Shizuku is not ready' $APP_LOG 2>/dev/null && echo Y" | grep -q Y; then
    res="NO-BINDER (the app refused to start the payload)"; break
  fi

  if ! online; then
    offline=1; echo "  [t=${t}s] device offline (panic reboot in progress)"
    continue
  fi
  if [ "$offline" = "1" ]; then
    # it came back -> that was a panic reboot
    res="PANIC(reboot)  $(pstore_line 'Comm: ')  pc=$(pstore_line 'pc : ')"
    break
  fi

  bi="$(boot_id)"
  if [ -n "$bi" ] && [ "$bi" != "$bi0" ]; then
    res="PANIC(boot_id changed)  $(pstore_line 'Comm: ')"; break
  fi
  if sh_ "grep -q 'doors open' $NATIVE_LOG 2>/dev/null && echo Y" | grep -q Y; then
    res="DOORS OPEN (root child up)"; break
  fi
  if [ "$DRY" = "1" ] && sh_ "grep -q 'dry-run: target recognised' $NATIVE_LOG 2>/dev/null && echo Y" | grep -q Y; then
    res="DRY-OK"; break
  fi
done
echo "[verdict] $res  (t=${t}s)"

echo
evidence

case "$res" in
  DOORS*|DRY-OK) : ;;
  *)
    echo "--- app side (host logcat tail) ---"
    grep -E "GhostLock\(|provider is null|binder received" "$HOST_LC" 2>/dev/null | tail -18
    ;;
esac

# ------------------------------------------------ per-run record (falsifiable)
# The archive says W1 lands ~67% (42/63) against upstream's ~95%, so the gap is
# the real defect -- not "the baseline".  The one correlate with a mechanism we
# have so far is the buddy/PCP state the payload itself prints: both archived
# "doors open" runs had memfree 226-237 MB / zone_free ~57k, while the failures
# had memfree 18-22 MB / zone_free ~5k.  Record it for EVERY run so the next N
# attempts can confirm or kill that hypothesis instead of guessing.
BENCH="$ROOT/shizuku-bench.csv"
[ -f "$BENCH" ] || echo "ts,route,boot_ms,memfree_kB,memavail_kB,zone_free,pcp_sum,alloc_pages_per_s,reclaim_pairs,outcome" > "$BENCH"
gv() { echo "$STATE_LINE" | grep -o "$1=[0-9]*" | head -1 | cut -d= -f2; }
ROUTE_OBS="$(sh_ "grep -o 'route=[a-z]*' $NATIVE_LOG 2>/dev/null | head -1 | cut -d= -f2")"
PAIRS_OBS="$(sh_ "grep -o 'reclaim: pairs=[0-9]*' $NATIVE_LOG 2>/dev/null | tail -1 | cut -d= -f2")"
printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,"%s"\n' \
  "$(date '+%Y-%m-%dT%H:%M:%S')" "${ROUTE_OBS:-?}" "$(gv boot_ms)" "$(gv memfree)" "$(gv memavail)" \
  "$(gv zone_free)" "$(gv pcp_sum)" "$(gv alloc_pages_per_s)" "${PAIRS_OBS:-?}" "$res" >> "$BENCH"
echo "[bench] recorded -> $BENCH"
tail -1 "$BENCH" | sed 's/^/  /'

echo
echo "=============== POST ==============="
wait_online || { echo "device offline after run"; exit 3; }
health
if [ "$DRY" = "0" ]; then
  echo "--- root session? ---"
  sh_ 'ls -la /data/local/tmp/su /data/local/tmp/.gllive 2>/dev/null; ps -A -o PID,USER,NAME 2>/dev/null | grep -E "magiskd|libghostlock" | head'
  echo "--- partition write-protect (boot must be ro=1) ---"
  sh_ 'su -c "for d in boot init_boot vbmeta dtbo; do printf \"%-10s ro=\" \$d; blockdev --getro /dev/block/by-name/\$d; done" 2>&1 | head -6'
fi
