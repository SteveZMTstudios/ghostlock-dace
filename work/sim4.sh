#!/usr/bin/env bash
# sim4.sh -- DEVICE-SIDE one-tap with a CLEAN BOOT BEFORE EVERY SHOT.
#
# WHY a reboot per shot: a Magisk session lives inside the boot that created it.
# If we merely tap again, the PREVIOUS session is still up and any "verdict" is
# satisfied by a session we did NOT create this time.  That is exactly how
# sim4's predecessor reported a bogus streak=3/3 on 2026-10-12 20:5x -- attempts
# 2 and 3 never even fired ("[ui] round 1..3: chip never found") yet were counted
# because magiskd from attempt 1 was still running.
#
# A clean boot makes each shot independent, which is the only honest reading of
# "3 consecutive successes".
#
# adb is used ONLY for: reboot, unlock (PIN), starting+authorising Shizuku,
# clearing stale artefacts, installing the apk, and reading evidence.
# The TRIGGER is a real tap on the app's own blue one-tap chip, located from a
# screenshot by its exact colour (find_chip.py); the exploit, the root window and
# the Magisk handoff all run inside the app / ShizukuUserService on the device.
set -u
cd "$(dirname "$0")"

LOCK=sim4.pid
if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK" 2>/dev/null)" 2>/dev/null; then
  echo "[fatal] another sim4.sh is running (pid $(cat $LOCK))"; exit 1
fi
echo $$ > "$LOCK"; trap 'rm -f "$LOCK"' EXIT

export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG=io.github.ghostlock.dace
NEED="${1:-3}"
PIN="${UNLOCK_PIN:-8848}"
APK=GhostLockApp/app/build/outputs/apk/debug/app-debug.apk
PY="C:/Users/stevezmt/.workbuddy/binaries/python/versions/3.13.12/python.exe"
RES=sim4-results.tsv

sh_() { timeout 40 adb $SER shell "$1" 2>&1 | tr -d '\r'; }
boot_id() { sh_ 'cat /proc/sys/kernel/random/boot_id' | grep -oE '^[0-9a-f-]{36}'; }
chip_xy() { adb $SER exec-out screencap 2>/dev/null | "$PY" find_chip.py 2>/dev/null; }

# STRICT success: magiskd must be in u:r:magisk:s0 AND a bare `su` must return
# u:r:magisk:s0.  Nothing else counts.
magisk_ok() {
  local md su
  md="$(sh_ 'ps -A -o PID,NAME,LABEL 2>/dev/null | grep -i magiskd | head -1')"
  case "$md" in *"u:r:magisk:s0"*) ;; *) return 1 ;; esac
  su="$(sh_ '/debug_ramdisk/magisk su -c "id" 2>&1 | head -1')"
  case "$su" in *"u:r:magisk:s0"*) ;; *) return 1 ;; esac
  printf '%s' "magiskd=[$md] su=[$su]"
  return 0
}

reboot_clean() {
  local old b i
  old="$(boot_id)"; echo "  [boot] old=$old"
  adb $SER reboot >/dev/null 2>&1
  for i in $(seq 1 60); do
    sleep 5
    b="$(boot_id)"
    if [ -n "$b" ] && [ "$b" != "$old" ] && [ "$(sh_ 'getprop sys.boot_completed')" = "1" ]; then
      echo "  [boot] new=$b after $((i*5))s"; BOOT="$b"; return 0
    fi
  done
  return 1
}

unlock() {
  local i u
  for i in $(seq 1 20); do
    u="$(sh_ "dumpsys user 2>/dev/null | grep -m1 'Unlock time'")"
    case "$u" in *[0-9]*) return 0 ;; esac
    sh_ 'input keyevent 224' >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 82'  >/dev/null 2>&1; sleep 1
    sh_ 'wm dismiss-keyguard' >/dev/null 2>&1; sleep 1
    sh_ "input text $PIN" >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 66' >/dev/null 2>&1; sleep 4
  done
  return 1
}

authorize() {
  # A STALE/DUPLICATE shizuku_server makes the app's UserService bind time out
  # ("UserService did not connect after 3 attempts", rc=-2) while the app still
  # displays "Shizuku: 就绪".  Always: kill every server, then start exactly one.
  sh_ 'pkill -f shizuku_server' >/dev/null 2>&1; sleep 1
  bash shizuku-start.sh >/dev/null 2>&1
  case "$(sh_ "dumpsys package $PKG 2>/dev/null | grep -m1 'manager.permission.API_V23:'")" in
    *granted=true*) ;;
    *) sh_ "pm grant $PKG moe.shizuku.manager.permission.API_V23" >/dev/null 2>&1 ;;
  esac
}

# Foreground the app and tap its blue one-tap chip.  Up to 3 rounds; a BACK press
# between rounds in case the app came up on its run-log screen.
drive() {
  local round i xy cx cy w
  for round in 1 2 3; do
    sh_ "am force-stop $PKG" >/dev/null 2>&1; sleep 2
    sh_ "am start -n $PKG/.MainActivity" >/dev/null 2>&1; sleep 5
    for i in $(seq 1 8); do sh_ 'input swipe 233 120 233 430 150' >/dev/null 2>&1; done
    sleep 1
    for i in $(seq 1 8); do
      xy="$(chip_xy)"
      case "$xy" in
        NONE*|ERR*|"")
          sh_ 'input swipe 233 380 233 250 200' >/dev/null 2>&1; sleep 1 ;;
        *)
          cx="$(echo "$xy" | awk '{print $1}')"; cy="$(echo "$xy" | awk '{print $2}')"
          echo "  [ui] chip at $cx,$cy ($xy)"
          sh_ "input tap $cx $cy" >/dev/null 2>&1
          for w in 1 2 3 4 5 6; do
            sleep 3
            if sh_ 'logcat -d -s GhostLock 2>/dev/null | tail -60' | grep -qE "GL\| <s> exec|GL\| <b> exec|GL\| \[settle\]|UserService"; then
              echo "  [ui] run started"; return 0
            fi
          done
          echo "  [ui] tap produced no run" ;;
      esac
    done
    echo "  [ui] round $round: chip not found (pressing BACK and retrying)"
    sh_ 'input keyevent 4' >/dev/null 2>&1; sleep 2
  done
  return 1
}

echo -e "shot\tboot\tresult\tverdict" > "$RES"
streak=0; shot=0
while [ "$shot" -lt 20 ] && [ "$streak" -lt "$NEED" ]; do
  shot=$((shot+1))
  echo "################ shot $shot (streak $streak/$NEED) ################"
  if ! reboot_clean; then echo "  [fatal] no new boot"; break; fi
  unlock || echo "  [warn] unlock not confirmed"
  authorize
  # clear stale artefacts so nothing from the previous boot can be mistaken for this one
  sh_ 'rm -rf /data/local/tmp/jailbreak /data/local/tmp/.ghostlock_native.log /data/local/tmp/magisk-handoff.log' >/dev/null 2>&1
  adb $SER logcat -c >/dev/null 2>&1

  # ground truth BEFORE the tap: there must be no Magisk yet
  if magisk_ok >/dev/null; then
    echo "  [warn] a Magisk session already exists before the tap -- not a clean shot"
  fi

  res="no-tap"
  if drive; then
    res="timeout"; t=0
    while [ "$t" -lt 540 ]; do
      sleep 10; t=$((t+10))
      b="$(boot_id)"
      if [ -z "$b" ] || [ "$b" != "$BOOT" ]; then res="PANIC"; break; fi
      if [ $((t % 30)) -eq 0 ]; then
        if magisk_ok >/dev/null; then res="magisk-up"; break; fi
        L="$(sh_ 'logcat -d -s GhostLock 2>/dev/null | tail -80')"
        case "$L" in *"payload exited"*|*"finished rc="*) res="finished" ;; esac
        [ "$res" = "finished" ] && break
      fi
    done
  fi

  v=""; ok=0
  if v="$(magisk_ok)"; then ok=1; fi
  echo "  result=$res -> ok=$ok ${v:-<no magisk>}"
  printf '%s\t%s\t%s\t%s\n' "$shot" "$BOOT" "$res" "${v:-none}" >> "$RES"

  # ---- ARCHIVE this shot's payload log BEFORE the next shot deletes it --------
  # The next iteration does `rm -f /data/local/tmp/.ghostlock_native.log`, so a
  # FAILED shot's log used to be destroyed unread -- which is exactly why the two
  # PANICs on 2026-10-12 23:4x could not be compared with the successful shot and
  # the discriminator (why `waiter+0x38` sometimes holds a foreign lock at FIRE)
  # could not be found.  The file survives a panic+reboot, so pull it HERE.
  ARCDIR="arc-$(date +%m%d_%H%M%S)-shot${shot}"
  mkdir -p "$ARCDIR"
  { echo "shot=$shot"; echo "boot=$BOOT"; echo "result=$res"; echo "ok=$ok"; echo "verdict=$v"; } > "$ARCDIR/meta.txt"
  adb $SER pull /data/local/tmp/.ghostlock_native.log "$ARCDIR/native.log" >/dev/null 2>&1 || true
  sh_ 'logcat -d -s GhostLock 2>/dev/null' > "$ARCDIR/logcat-GhostLock.txt" 2>/dev/null
  sh_ 'for h in /data/local/tmp /data/local/tmp/glh; do [ -f "$h/magisk-handoff.log" ] && cat "$h/magisk-handoff.log"; done' > "$ARCDIR/handoff.log" 2>/dev/null
  echo "  [arc] $ARCDIR native.log=$(wc -l < "$ARCDIR/native.log" 2>/dev/null || echo 0) lines"

  if [ "$ok" = "1" ]; then
    streak=$((streak+1)); echo "  [OK] streak=$streak/$NEED"
  else
    streak=0; echo "  [MISS] streak reset"
  fi
done

echo "################ done: shots=$shot best_streak=$streak ################"
cat "$RES"
