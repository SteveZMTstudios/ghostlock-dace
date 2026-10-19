#!/usr/bin/env bash
# sim3.sh -- run the ONE-TAP flow from the DEVICE until N CONSECUTIVE successes.
#
# Division of labour, deliberately:
#   * adb is used ONLY for authorization (Shizuku server + its permission) and
#     for DEPLOYMENT (installing the apk).  It never drives the exploit.
#   * The trigger is a real UI tap on the watch: the app is opened from the wear
#     LAUNCHER and the "一键越狱" chip is tapped through uiautomator bounds
#     (ui.sh), i.e. the same input events a finger produces.
#   * The exploit, the root window and the Magisk handoff all happen inside the
#     app / the Shizuku UserService process, on the device.
#
#   sim3.sh [consecutive] [max_attempts]
set -u
cd "$(dirname "$0")"

# ---- SINGLE INSTANCE ---------------------------------------------------------
# Two sim3.sh loops BOTH force-stop the app and tap the chip, so they destroy each
# other's runs and interleave rows into the same results file (measured 18:3x:
# duplicate attempt rows and a wrecked streak count).  A pidfile makes that
# impossible.
LOCK=sim3.pid
if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK" 2>/dev/null)" 2>/dev/null; then
  echo "[fatal] another sim3.sh is already running (pid $(cat "$LOCK"))"; exit 1
fi
echo $$ > "$LOCK"
trap 'rm -f "$LOCK"' EXIT

export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG=io.github.ghostlock.dace
NEED="${1:-3}"
MAXA="${2:-20}"
PIN="${UNLOCK_PIN:-8848}"
APK=GhostLockApp/app/build/outputs/apk/debug/app-debug.apk
RES=sim3-results.tsv

sh_() { timeout 40 adb $SER shell "$1" 2>&1 | tr -d '\r'; }
boot_id() { sh_ 'cat /proc/sys/kernel/random/boot_id' | grep -oE '^[0-9a-f-]{36}'; }
PY="C:/Users/stevezmt/.workbuddy/binaries/python/versions/3.13.12/python.exe"
# Locate the one-tap chip by its exact painted colour (see find_chip.py).  A
# screenshot is far lighter than `uiautomator dump`, which this 1.8 GB device
# OOM-kills whenever the 200 MB app is in the foreground.
chip_xy() { adb $SER exec-out screencap 2>/dev/null | "$PY" find_chip.py 2>/dev/null; }

unlock() {
  for i in $(seq 1 20); do
    u="$(sh_ "dumpsys user 2>/dev/null | grep -m1 'Unlock time'")"
    case "$u" in *[0-9]*) return 0 ;; esac
    sh_ 'input keyevent 224' >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 82'  >/dev/null 2>&1; sleep 1
    sh_ 'wm dismiss-keyguard' >/dev/null 2>&1; sleep 1
    sh_ "input text $PIN"    >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 66'  >/dev/null 2>&1; sleep 4
  done
  return 1
}

authorize() {
  # A STALE / DUPLICATE shizuku_server makes the app's UserService bind time out
  # ("UserService did not connect after 3 attempts", rc=-2) even though the app
  # reports "Shizuku: 就绪".  Measured 2026-10-12 18:1x: two shizuku_server
  # processes were up and every run died at the binder; a clean single restart
  # fixed it immediately.  So ALWAYS: kill every server, then start exactly one.
  sh_ 'pkill -f shizuku_server' >/dev/null 2>&1
  sleep 1
  bash shizuku-start.sh >/dev/null 2>&1
  g="$(sh_ "dumpsys package $PKG 2>/dev/null | grep -m1 'manager.permission.API_V23:'")"
  case "$g" in *granted=true*) ;; *) sh_ "pm grant $PKG moe.shizuku.manager.permission.API_V23" >/dev/null 2>&1 ;; esac
}

wait_boot() {
  for i in $(seq 1 60); do
    [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && return 0
    sleep 5
  done
  return 1
}

# Foreground the app, then let the app's OWN UI be the trigger.
#
# The launcher route (keyevent 264/265 + scroll) proved NON-DETERMINISTIC on this
# watch: the same key opened the app list once and the notification stream the
# next time (measured 17:5x).  So the app is brought to the foreground with
# `am start` -- DEPLOYMENT, the same thing tapping its icon does -- and the
# TRIGGER is a real tap on the app's own "一键越狱 shell 域 (不重启)" chip.  The
# chip is found from a SCREENSHOT by its exact colour (#1976D2, MainActivity.kt
# line 753), which needs no uiautomator and cannot be OOM-killed.  The exploit,
# the root window and the Magisk handoff all still run inside the app /
# ShizukuUserService on the device; adb never drives the payload.
drive() {
  # A clean app process guarantees the primary chip is in its `else` state
  # ("一键越狱…"): if the previous attempt left uiState.running true, the chip
  # would render ORANGE and be unfindable.  The exploit itself lives in the
  # ShizukuUserService / the setsid'd listener, and the loop only calls this
  # after the previous attempt reached a terminal condition, so nothing in flight
  # is lost.
  #
  # UP TO THREE ROUNDS.  A single round used to give up with "chip never found"
  # (measured 18:38 attempt 2), which then burned the whole 9-minute observe
  # window for nothing -- the app can come up slowly under memory pressure.
  local round i xy cx cy w
  for round in 1 2 3; do
    sh_ "am force-stop $PKG" >/dev/null 2>&1
    sleep 2
    sh_ "am start -n $PKG/.MainActivity" >/dev/null 2>&1
    sleep 5
    # start from the top of the list, then walk DOWN until the blue chip shows
    for i in $(seq 1 10); do sh_ 'input swipe 233 120 233 430 150' >/dev/null 2>&1; done
    sleep 1
    for i in $(seq 1 14); do
      xy="$(chip_xy)"
      case "$xy" in
        NONE*|ERR*|"") sh_ 'input swipe 233 380 233 250 200' >/dev/null 2>&1; sleep 1 ;;
        *)
          cx="$(echo "$xy" | awk '{print $1}')"; cy="$(echo "$xy" | awk '{print $2}')"
          echo "[ui] one-tap chip at $cx,$cy ($xy)"
          sh_ "input tap $cx $cy" >/dev/null 2>&1
          # confirm the tap landed: the app logs receipt (or a bind error) within a
          # few seconds.  Poll rather than a single look -- the UserService bind
          # alone can take ~3-5 s.
          for w in 1 2 3 4 5 6; do
            sleep 3
            if sh_ 'logcat -d -s GhostLock 2>/dev/null | tail -60' | grep -qE "GL\| <s> exec|GL\| <b> exec|GL\| \[settle\]|UserService"; then
              echo "[ui] run started"; return 0
            fi
          done
          echo "[ui] tap produced no run"
          ;;
      esac
    done
    echo "[ui] round $round: chip never found"
  done
  return 1
}

verdict() {
  local m="${1:-run}"
  local md su
  md="$(sh_ 'ps -A -o PID,NAME,LABEL 2>/dev/null | grep -i magiskd | head -1' | tr '\t' ' ')"
  su="$(sh_ '/debug_ramdisk/magisk su -c "id" 2>&1 | head -1')"
  local ok=0
  case "$md" in *"u:r:magisk:s0"*) case "$su" in *"u:r:magisk:s0"*) ok=1 ;; esac ;; esac
  # keep the field free of tabs so the TSV stays well-formed
  printf '%s|magiskd=%s|su=%s' "$ok" "${md:-none}" "$(echo "${su:-none}" | tr '\t' ' ')"
}

echo -e "attempt\tboot0\tboot1\tresult\tdoors\tmagisk" > "$RES"
streak=0; attempt=0; boot_prev=""
while [ "$attempt" -lt "$MAXA" ] && [ "$streak" -lt "$NEED" ]; do
  attempt=$((attempt+1))
  echo "################ attempt $attempt (streak $streak/$NEED) ################"
  wait_boot || echo "[warn] boot flag never set"
  unlock || echo "[warn] unlock not confirmed"
  authorize
  b0="$(boot_id)"
  adb logcat -c >/dev/null 2>&1
  sh_ 'rm -f /data/local/tmp/.ghostlock_native.log /data/local/tmp/magisk-handoff.log' >/dev/null 2>&1

  if drive; then
    # observe until a terminal condition or 9 minutes
    res="timeout"; t=0
    while [ "$t" -lt 540 ]; do
      sleep 10; t=$((t+10))
      b1="$(boot_id)"
      if [ -z "$b1" ] || [ "$b1" != "$b0" ]; then res="PANIC"; break; fi
      # Poll the HEAVY probes only every 3rd tick.  The exploit's window is
      # milliseconds wide and the machine must stay quiet while the stamp lives;
      # hammering adb (logcat -d is ~400 lines over the wire) every 10 s was
      # itself load on the very cores we need idle.
      if [ $((t % 30)) -eq 0 ]; then
      L="$(sh_ 'logcat -d -s GhostLock 2>/dev/null | tail -80')"
      case "$L" in *"payload exited"*|*"finished rc="*) res="finished" ;; esac
      [ "$res" = "finished" ] && break
      D="$(sh_ '/debug_ramdisk/magisk -v 2>/dev/null || true')"
      # MUST validate the CONTENT.  When the device panics, adb prints its error
      # ("adb.exe: no devices/emulators found") to STDOUT, so a bare -n test
      # counted EVERY panic as a Magisk success (measured 20:0x: attempts 2-5 all
      # read "magisk-up" in the table and were all PANICs in reality).
      case "$D" in *MAGISK*) res="magisk-up"; break ;; esac
      fi
    done
  else
    # The tap never took.  Do NOT burn the observe window on a run that is not
    # happening (measured 18:38: a failed tap cost the full 9 minutes).
    res="no-tap"
  fi

  b1="$(boot_id)"
  doors="$(sh_ 'grep -ac "doors open" /data/local/tmp/.ghostlock_native.log 2>/dev/null || echo 0' | grep -oE '[0-9]+' | head -1)"; doors="${doors:-0}"
  v="$(verdict "$attempt")"
  ok="${v%%|*}"
  mag="${v#*|}"
  echo "  result=$res doors=$doors -> $v"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$attempt" "$b0" "$b1" "$res" "$doors" "$mag" >> "$RES"

  if [ "$res" != "PANIC" ] && [ "$ok" = "1" ]; then
    streak=$((streak+1)); echo "  [OK] streak=$streak/$NEED"
  else
    streak=0; echo "  [MISS] streak reset"
  fi
done

echo "################ done: attempts=$attempt best_streak=$streak ################"
column -t -s $'\t' "$RES" 2>/dev/null || cat "$RES"
