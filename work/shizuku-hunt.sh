#!/usr/bin/env bash
# =============================================================================
# shizuku-hunt.sh -- repeat the Shizuku chain (AFU + `am kill-all`) until "doors
# open", so the hit rate can be measured and a completed run can be caught.
#
# Why this shape (all measured 2026-10-06):
#   * BFU  => ShizukuProvider is never instantiated => the server has nobody to
#     push the binder to => the app reports NOT_RUNNING.  So AFU is mandatory.
#   * AFU does NOT starve the buddy pool: `am kill-all` took MemFree from
#     12,660 kB to 125,880 kB (and 297,436 kB on another try) -- above the
#     237/240 MB the two archived doors-open runs had.  So the "post-boot
#     window" is really a MEMORY state, and it is reachable on demand.
#   * With that, one run landed W1 AND W2 (`mcast route won` + `enforce=0 --
#     write LANDED` twice) before dying in walk#3.  The exploit is probabilistic
#     (a missed walk panics), so repetition is the point.
#
# AFU is obtained, in order: (1) if already AFU, go; (2) try an AUTOMATED
# keyguard dismiss with $UNLOCK_PIN; (3) otherwise wait up to $WAIT_MANUAL s for
# a human swipe, and exit 9 = NEED-MANUAL-UNLOCK if that never happens.
#
# $UNLOCK_PIN is read from the ENVIRONMENT and is never written to disk or
# echoed.  Unset it and the script simply waits for a human.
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

N="${1:-6}"
RUN_CAP="${RUN_CAP:-150}"
WAIT_MANUAL="${WAIT_MANUAL:-150}"
ROUTE_OVERRIDE="${ROUTE_OVERRIDE-}"
# Host trim is OFF by default -- see the note at its call site (disproven lever,
# and it HURTS when the system has nothing left to kill).
HOST_TRIM="${HOST_TRIM:-0}"
# Steve 2026-10-06 (A7): permissive is a SUPPORTED Android state.  Do not treat
# it as an emergency and do not reboot for it unless explicitly asked.
PERMISSIVE_REBOOT="${PERMISSIVE_REBOOT:-0}"
# Managed runtime for the crash parser (see crash-parse.py for why it exists).
PY="C:/Users/stevezmt/.workbuddy/binaries/python/versions/3.13.12/python.exe"
# LANDMINE, 4th occurrence in this project: MSYS_NO_PATHCONV=1 (which we need so
# adb does not mangle DEVICE paths) also stops Git Bash from translating HOST
# paths.  ROOT is therefore /e/Users/... which the Windows python cannot open,
# so the first version of the crash call silently produced nothing and every
# attempt reported "crash: <no report>" even though the pstore had a `pc :`.
# Convert explicitly, and never let the caller swallow the parser's stderr.
PYDIR="$(printf '%s' "$ROOT" | sed 's|^/\([a-zA-Z]\)/|\U\1:/|')"
RUN_DIR_WIN=""
win_path() { printf '%s' "$1" | sed 's|^/\([a-zA-Z]\)/|\U\1:/|'; }

sh_() { timeout 60 adb shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
boot_id() { sh_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | head -1; }
pstore_line() { sh_ "for f in /sys/fs/pstore/dmesg-ramoops-0 /sys/fs/pstore/console-ramoops-0; do grep -m1 '$1' \$f 2>/dev/null; done" | head -1; }
is_afu() {
  local ce st
  ce="$(sh_ 'getprop sys.user.0.ce_available')"
  [ "$ce" = "true" ] && return 0
  st="$(sh_ 'dumpsys user 2>/dev/null | grep -m1 "State:"')"
  echo "$st" | grep -q RUNNING_UNLOCKED
}
wait_device() {
  local t=0
  while [ "$t" -lt 240 ]; do
    if online && [ "$(sh_ 'getprop sys.boot_completed')" = "1" ]; then return 0; fi
    sleep 5; t=$((t + 5))
  done
  return 1
}
try_unlock_pin() {
  [ -n "${UNLOCK_PIN:-}" ] || return 1
  echo "[unlock] trying automated keyguard dismiss (PIN from \$UNLOCK_PIN, not logged)"
  # ONE adb call.  Landmine measured 2026-10-06 13:5x: KEYCODE_POWER (26) is a
  # TOGGLE -- on a device sitting in AOD/Doze (`mWakefulness=Dozing`, focus on
  # `AodLayer+KeyguardLayer`) it puts the watch to SLEEP, so `input text` lands
  # on the AOD surface and the PIN never reaches a pad; the run then sat in BFU
  # for 150 s and aborted.  224 = KEYCODE_WAKEUP is idempotent.  With
  # 224 -> MENU(82) -> dismiss-keyguard -> PIN -> ENTER it unlocks on the FIRST
  # try (verified 2026-10-06 14:0x).  The PIN is interpolated into the
  # device-side command string and is never printed.
  sh_ "input keyevent 224; sleep 1; input keyevent 82; sleep 1; wm dismiss-keyguard; sleep 1; input text ${UNLOCK_PIN}; sleep 1; input keyevent 66; sleep 3; true" >/dev/null 2>&1
  is_afu
}
wait_afu() {
  local cap="$1" t=0
  is_afu && { echo "[unlock] already AFU"; return 0; }
  try_unlock_pin && { echo "[unlock] AFU reached via PIN"; return 0; }
  echo "[unlock] not AFU yet -- waiting up to ${cap}s for a human swipe"
  while [ "$t" -lt "$cap" ]; do
    sleep 5; t=$((t + 5))
    is_afu && { echo "[unlock] AFU reached (manual) after ${t}s"; return 0; }
  done
  return 1
}
ensure_server() {
  if [ -n "$(sh_ 'ps -A -o NAME 2>/dev/null | grep -m1 "^shizuku_server$"')" ]; then
    return 0
  fi
  echo "[shizuku] server not running -- starting it (and keeping the shell alive 5s)"
  sh_ "d=\$(dirname \"\$(pm path $PKG_SHZ | sed s/^package://)\"); \
       for abi in arm arm64; do L=\"\$d/lib/\$abi/libshizuku.so\"; \
         [ -x \"\$L\" ] && { nohup \"\$L\" >/data/local/tmp/shizuku.start.log 2>&1 & sleep 5; echo \"started \$L\"; break; }; done" \
    | sed 's/^/[shizuku] /'
}

echo "############ shizuku-hunt: N=$N ############"
BENCH="$ROOT/shizuku-bench.csv"
[ -f "$BENCH" ] || echo "ts,route,boot_ms,memfree_kB,memavail_kB,zone_free,pcp_sum,alloc_pages_per_s,reclaim_pairs,outcome" > "$BENCH"

# ---- evidence fidelity --------------------------------------------------------
# Two gaps burned us on 2026-10-06 12:5x: (a) the hunt captured no logcat, so an
# attempt that never spawned had NO app-side evidence at all; (b) the payload's
# native log is truncated on every spawn, so only the LAST attempt's detail
# survived -- attempt 2's brand-new crash site (__alloc_pages_slowpath) was lost
# with it.  So: one continuous filtered logcat for the whole run, and a per-
# attempt copy of the native log + pstore before the next fire.
RUN_DIR="$ROOT/bench-$(date +%Y-%m-%d_%H%M%S)_hunt"
mkdir -p "$RUN_DIR"
echo "[evidence] $RUN_DIR"
( timeout $((N * (RUN_CAP + 180))) adb logcat -v time \
    -s GhostLock:V Shizuku:V ShizukuProvider:V GhostLockShizuku:V GhostLockSvc:V \
    > "$RUN_DIR/logcat.txt" 2>&1 & )

for attempt in $(seq 1 "$N"); do
  A0=$SECONDS
  echo
  echo "=========== attempt $attempt / $N ==========="
  wait_device || { echo "[abort] device never came back"; exit 3; }
  echo "[t] +$((SECONDS-A0))s device up"
  wait_afu "$WAIT_MANUAL" || { echo "[abort] NEED-MANUAL-UNLOCK (BFU: unlock the watch, then re-run)"; exit 9; }
  echo "[t] +$((SECONDS-A0))s AFU"
  ensure_server
  echo "[t] +$((SECONDS-A0))s server"
  MEM_BEFORE="$(sh_ 'grep -m1 ^MemFree /proc/meminfo; awk "/pages free/{s+=\$3} END{print \"zone_free=\"s}" /proc/zoneinfo' | tr "\n" " ")"
  echo "[mem] before trim : $MEM_BEFORE"
  # Host-side pre-trim.  DISPROVEN as a lever (2026-10-06 20:5x: adb route with
  # a pre-fire `am kill-all` landed W1 4/6, same ballpark as the 9/10 baseline),
  # and when there is nothing left to kill it makes things WORSE -- measured
  # 21:1x: MemFree 18,596 -> 10,100 kB because `am` itself is an ART process.
  # Default OFF; HOST_TRIM=1 re-enables it for an A/B.
  if [ "${HOST_TRIM:-0}" = "1" ]; then
    sh_ 'am kill-all' >/dev/null 2>&1
    MEM_AFTER="$(sh_ 'grep -m1 ^MemFree /proc/meminfo; awk "/pages free/{s+=\$3} END{printf \"zone_free=%d\", s}" /proc/zoneinfo')"
    echo "[mem] after  trim : $MEM_AFTER"
  else
    MEM_AFTER="$MEM_BEFORE (host trim disabled)"
  fi

  # runner_env is a FULL REPLACEMENT of the app's sticky override string, so
  # every fire passes it -- otherwise a leftover `GHOSTLOCK_ROUTE=tcp` from an
  # earlier experiment silently reconfigures the run (measured 2026-10-06).
  extra=""
  if [ -n "${RUNNER_ENV-}" ]; then extra="--es runner_env '${RUNNER_ENV}'"
  elif [ -n "$ROUTE_OVERRIDE" ]; then extra="--es runner_env GHOSTLOCK_ROUTE=$ROUTE_OVERRIDE"
  else extra="--es runner_env ''"; fi
  PRE_MTIME="$(sh_ "stat -c %Y $NATIVE_LOG 2>/dev/null")"
  bi0="$(boot_id)"
  sh_ "am force-stop $PKG_APP" >/dev/null
  sh_ "am start -n $PKG_APP/.RunActivity --ez autorun true --es route shizuku $extra" >/dev/null
  MEM_AT_FIRE="$(sh_ 'grep -m1 ^MemFree /proc/meminfo; awk "/pages free/{s+=\$3} END{printf \"zone_free=%d\", s}" /proc/zoneinfo')"
  echo "[fire] $MEM_AT_FIRE"

  t=0; res="timeout"; offline=0; last_stage=""
  # EVENT-DRIVEN stop (S0, 2026-10-06 22:1x).  Before this the loop simply slept
  # to RUN_CAP=150 s even when the payload had already exited at t=20 s, which is
  # where most of the ~7 min/attempt went.  One adb round-trip now answers every
  # question needed to decide whether to stop.
  #
  # ***** PARSE BY LABEL, NEVER BY LINE POSITION (bug found 2026-10-06 23:5x) *****
  # The first version emitted five bare values and read them with `sed -n Np`.
  # That FABRICATED A SUCCESS: when adb prepends an error line (it does -- e.g.
  # "adb.exe: device 'C101X36101815' not found", seen in B2 attempt 4) every
  # later line shifts by one, so `doors` picked up the adb error text, the test
  # `[ "$doors" != "0" ]` was true, and the loop declared DOORS OPEN and stopped
  # the whole run on a device whose native log contained zero occurrences of
  # "doors open" (verified afterwards: grep -c => 0 on the live file AND in the
  # archive).  Every value is now self-labelled and read back by label, and the
  # counters are guarded against non-numeric junk.
  while [ "$t" -lt "$RUN_CAP" ]; do
    sleep 5; t=$((t + 5))
    if ! online; then offline=1; continue; fi
    if [ "$offline" = "1" ]; then res="PANIC(reboot)"; break; fi
    bi="$(boot_id)"
    if [ -n "$bi" ] && [ "$bi" != "$bi0" ]; then res="PANIC(boot_id changed)"; break; fi
    # NOTE: $NATIVE_LOG is spelled out literally below on purpose -- the whole
    # device command is single-quoted so the HOST shell does not expand anything.
    # Two toybox quirks found while testing this on the device: `grep -c PAT FILE`
    # prints "FILE:COUNT" (not just the count), and a `< $L` stdin redirect inside
    # "$( )" silently yielded EMPTY.  So: pass the path, print labels, and let the
    # host side take the trailing digits.  The stage pattern has no `[` in it --
    # escaping a bracket class through adb + sh + quoting is what silently
    # produced an empty stage in the first attempt at this.
    snap="$(sh_ 'L=/data/local/tmp/.ghostlock_native.log; \
                 echo "doors=$(grep -c \"doors open\" $L 2>/dev/null)"; \
                 echo "stage=$(grep -oE \"=== [A-Za-z0-9:_ .+-]+ ===\" $L 2>/dev/null | tail -1)"; \
                 echo "complete=$(grep -c \"exploit complete\" $L 2>/dev/null)"; \
                 echo "noroot=$(grep -c \"NO root channel reachable\" $L 2>/dev/null)"; \
                 echo "alive=$(ps -A -o NAME 2>/dev/null | grep -c \"^libghostlock64.so$\")"')"
    snap_get() { printf '%s\n' "$snap" | grep -m1 "^$1=" | cut -d= -f2- | tr -d '\r'; }
    # Take the trailing digits: handles both "0" and "path:0".  A value with no
    # trailing digits is noise, not a count -- return empty so the caller retries
    # instead of guessing.  (This guard is what would have caught the fabricated
    # DOORS OPEN.)
    numtail() { printf '%s' "$1" | tr -d ' ' | grep -oE '[0-9]+$'; }
    doors="$(numtail "$(snap_get doors)")"
    last_stage="$(snap_get stage | sed 's/^ *//')"
    done_="$(numtail "$(snap_get complete)")"
    noroot="$(numtail "$(snap_get noroot)")"
    alive="$(numtail "$(snap_get alive)")"
    if [ -z "$alive" ] || [ -z "$doors" ]; then
      # Could not read the device unambiguously this tick -- retry, do not guess.
      printf '[warn] snapshot unparseable at t=%ss (%s) -- retrying\n' "$t" \
             "$(printf '%s' "$snap" | head -1 | cut -c1-60)"
      continue
    fi
    [ "$doors" != "0" ] && { res="DOORS OPEN"; break; }
    if [ "$alive" = "0" ]; then
      # Payload is gone: this attempt is over.  Name the terminal state.
      if [ "${noroot:-0}" != "0" ]; then res="NO-ROOT-CHANNEL"
      elif [ "${done_:-0}" != "0" ]; then res="COMPLETE(no root channel)"
      else res="exited"; fi
      break
    fi
    if sh_ "grep -qE 'did not arrive within|Shizuku is not ready' $APP_LOG 2>/dev/null && echo Y" | grep -q Y; then res="NO-BINDER"; break; fi
  done

  T_USED="$t"          # the archive wait below resets t; keep the real value
  POST_MTIME="$(sh_ "stat -c %Y $NATIVE_LOG 2>/dev/null")"
  fresh=1; [ "${PRE_MTIME:-none}" = "$POST_MTIME" ] && fresh=0
  STATE_LINE="$(sh_ "grep -m1 '^\[+\] state ' $NATIVE_LOG 2>/dev/null")"
  gv() { echo "$STATE_LINE" | grep -o "$1=[0-9]*" | head -1 | cut -d= -f2; }
  echo "[verdict] $res  (t=${t}s, fresh=$fresh) last_stage=${last_stage:-?}"
  [ "$fresh" = "0" ] && echo "  !! native log NOT rewritten -> payload never spawned; stale evidence"
  sh_ "grep -m1 -E 'build config' $NATIVE_LOG; grep -m1 '^\[+\] state ' $NATIVE_LOG; grep -o 'reclaim: pairs=[0-9]* used=[0-9]* queued_frag_pages=[0-9]*' $NATIVE_LOG | tail -1; grep -c 'write LANDED' $NATIVE_LOG" 2>/dev/null | sed 's/^/  /'
  # NOTE: do NOT print a "panicsite" here from the LIVE /sys/fs/pstore -- when
  # this attempt did not panic that file still holds the PREVIOUS attempt's
  # record (measured 22:1x: attempts 1-5 all echoed "T1458 / 200.570002").
  # The crash site is derived from this attempt's own archive, below.

  # ---- archive this attempt before the next fire overwrites anything ---------
  # Wait for the device first: on a panic the log lives in /data (survives), but
  # /data is not mounted during early boot, so reading too soon returns ENOENT.
  # TIMING (B2, 23:2x): this block is where the wall clock actually goes --
  # verdict landed at ~+55 s but '[t] archived' was at +170..+260 s, i.e. ~150 to
  # ~200 s per attempt is spent here, not in the run.  The marks below split it
  # into (a) waiting for adb to come back after the panic reboot and (b) pulling
  # two ~300 KB pstore dumps for every attempt.
  t=0; until online; do sleep 5; t=$((t + 5)); [ "$t" -gt 180 ] && break; done
  echo "[t] +$((SECONDS-A0))s adb back (waited ${t}s)"
  adb shell "cat $NATIVE_LOG"             > "$RUN_DIR/attempt-$attempt.native.log"  2>/dev/null
  echo "[t] +$((SECONDS-A0))s native log pulled"
  adb shell 'cat /sys/fs/pstore/dmesg-ramoops-0'   > "$RUN_DIR/attempt-$attempt.ramoops.txt" 2>/dev/null
  echo "[t] +$((SECONDS-A0))s ramoops pulled"
  adb shell 'cat /sys/fs/pstore/console-ramoops-0' > "$RUN_DIR/attempt-$attempt.console.txt" 2>/dev/null
  echo "[t] +$((SECONDS-A0))s console pulled"
  # Crash site from THIS attempt's own archive, parsed in order.  Taking the
  # first `pc :` in the dump is how I mis-classified a whole batch: every pstore
  # opens with an unrelated `WARNING ... __alloc_pages_slowpath+0xa68` (which is
  # just WARN_ON_ONCE_GFP).  crash-parse.py reports both initiating and terminal.
  # bootreason is the ONLY reliable way to tell an Oops panic from a wedged
  # kernel that the watchdog rebooted (POC-GUIDE §6.5) -- both just drop adb.
  BOOTREASON="$(sh_ 'getprop ro.boot.bootreason')"
  # DID THIS ATTEMPT PANIC AT ALL?  /sys/fs/pstore keeps the MOST RECENT record,
  # so if this attempt did not panic the file still holds the PREVIOUS attempt's
  # crash.  Measured on B1 (22:3x): attempt 1 ended in `timeout` and SURVIVED --
  # it reached `exploit complete` with 3 surviving walks -- yet its archived
  # pstore showed `rt_mutex_adjust_prio_chain+0x4b8`, i.e. the crash of an
  # earlier boot.  Reporting that as this attempt's crash is a fabricated
  # failure.  boot_id unchanged => this attempt did not panic => the record is
  # stale and must be labelled as such.
  if [ "$(boot_id)" = "$bi0" ]; then PANICKED=0; else PANICKED=1; fi
  case "$res" in PANIC*) PANICKED=1;; esac
  CRASH=""
  if [ "$PANICKED" = "0" ]; then
    CRASH="<none: this attempt did NOT panic; the pstore record belongs to an earlier boot>"
  else
    for f in "attempt-$attempt.ramoops.txt" "attempt-$attempt.console.txt"; do
      [ -s "$RUN_DIR/$f" ] || continue
      part="$("$PY" "$PYDIR/crash-parse.py" "$(win_path "$RUN_DIR/$f")" 2>&1 \
              | grep -E 'fatal pc|fault =' | head -3 \
              | sed 's/^ *//' | tr '\n' ';' | tr -s ' ')"
      [ -n "$part" ] && CRASH="${CRASH}${f%%.txt}: $part | "
    done
    # If python itself failed, say so loudly instead of reporting "no report".
    [ -z "$CRASH" ] && CRASH="<no pc found; files: $(ls -s "$RUN_DIR"/attempt-$attempt.ramoops.txt "$RUN_DIR"/attempt-$attempt.console.txt 2>/dev/null | tr '\n' ' ')>"
  fi
  echo "  crash: ${CRASH}"
  echo "  bootreason: ${BOOTREASON:-?}  panicked=$PANICKED"
  {
    echo "attempt=$attempt outcome=$res t=${T_USED}s fresh=$fresh last_stage=$last_stage"
    echo "bootreason=$BOOTREASON panicked=$PANICKED"
    echo "host_mem_before_trim=$MEM_BEFORE"
    echo "host_mem_after_trim=$MEM_AFTER"
    echo "host_mem_at_fire=$MEM_AT_FIRE"
    echo "state_line=$STATE_LINE"
    echo "crash=$CRASH"
  } > "$RUN_DIR/attempt-$attempt.summary.txt"
  echo "[evidence] attempt $attempt archived ($(wc -c < "$RUN_DIR/attempt-$attempt.native.log" 2>/dev/null) B native log)"
  echo "[t] +$((SECONDS-A0))s archived  ==> per-attempt total $((SECONDS-A0))s"

  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,"%s"\n' \
    "$(date '+%Y-%m-%dT%H:%M:%S')" "$(sh_ "grep -o 'route=[a-z]*' $NATIVE_LOG 2>/dev/null | head -1 | cut -d= -f2")" \
    "$(gv boot_ms)" "$(gv memfree)" "$(gv memavail)" "$(gv zone_free)" "$(gv pcp_sum)" "$(gv alloc_pages_per_s)" \
    "$(sh_ "grep -o 'reclaim: pairs=[0-9]*' $NATIVE_LOG 2>/dev/null | tail -1 | cut -d= -f2")" "$res" >> "$BENCH"

  case "$res" in
    "DOORS OPEN")
      echo "[hunt] *** DOORS OPEN *** -- stopping here so the caller can use the permissive window"
      exit 0 ;;
  esac

  # ---- permissive is NOT an emergency (Steve 2026-10-06, A7) ----------------
  # Android fully supports SELinux permissive unless the firmware deliberately
  # restricts it.  The genuinely destructive case is `selinux_state.initialized`
  # bit0 = 0 (every new inode then lands with no security xattr and stays
  # u:object_r:unlabeled:s0 forever) -- and that is unrelated to permissive, and
  # already blocked by the write primitive's parity gate.  So: report it, and
  # reboot only when explicitly asked (PERMISSIVE_REBOOT=1).
  ENF="$(sh_ 'getenforce')"
  if [ "$ENF" != "Enforcing" ]; then
    if [ "$PERMISSIVE_REBOOT" = "1" ]; then
      echo "[..] enforce=$ENF -- PERMISSIVE_REBOOT=1, rebooting"
      adb reboot >/dev/null 2>&1
      t=0; until online; do sleep 5; t=$((t + 5)); [ "$t" -gt 240 ] && break; done
      echo "[..] back: enforce=$(sh_ 'getenforce') uptime=$(sh_ 'cut -d. -f1 /proc/uptime')s"
    else
      echo "[..] enforce=$ENF -- leaving it (permissive is supported; not an emergency)"
    fi
  fi
done
echo
echo "[hunt] finished $N attempts without doors open; see $BENCH"
exit 1
