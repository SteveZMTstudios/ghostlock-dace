#!/usr/bin/env bash
# alerts.sh -- audible status for an ignition, so nobody has to touch the watch
# (or squint at adb) during the ~3-6 minute wait.
#
# Why: the payload must run undisturbed, so the operator cannot interact with
# the device; and until now there was no way to tell "it has not started yet"
# from "it is running" from "it already died" without polling by hand.
#
# Usage:
#   work/alerts.sh play  start|success|fail      play one cue
#   work/alerts.sh wait  [timeout_sec]           watch one ignition, cue the
#                                                transitions, exit on the verdict
#   work/alerts.sh test                          play all three cues in order
#
# Sounds (override with ALERT_START / ALERT_SUCCESS / ALERT_FAIL):
#   start   -> Windows Proximity Connection.wav    (payload began running)
#   success -> Windows Proximity Notification.wav  (root + W3 + handoff reached)
#   fail    -> chord.wav                           (panic / gave up / timeout)
#
# Playback: ffplay (ships with ffmpeg) in the background so the watcher is never
# blocked.  Set ALERT_MUTE=1 to print instead of play (for logs / CI).
set -uo pipefail

MEDIA="${MEDIA:-/c/Windows/Media}"
ALERT_START="${ALERT_START:-$MEDIA/Windows Proximity Connection.wav}"
ALERT_SUCCESS="${ALERT_SUCCESS:-$MEDIA/Windows Proximity Notification.wav}"
ALERT_FAIL="${ALERT_FAIL:-$MEDIA/chord.wav}"

adb() { MSYS_NO_PATHCONV=1 command adb "$@"; }
# During a kernel panic the watch reboots, and while it is coming back `adb
# shell` can BLOCK for minutes.  Measured 2026-10-04 01:26: the watcher missed
# the boot-id change entirely (it was stuck inside one adb call), reported
# "timed out with no verdict" 5 minutes after the device had already panicked and
# rebooted, and the harness then waited the full 330 s.  Every adb call from the
# watcher is therefore bounded.
adt() { timeout 8 adb "$@"; }
ts()  { date '+%H:%M:%S'; }
# Package the dumplog nudge targets (see the watcher loop).
CUE_PKG="${CUE_PKG:-io.github.ghostlock.dace}"
say() { printf '[%s] %s\n' "$(ts)" "$*"; }

play() {
  local kind="$1" file="" backlog=""
  case "$kind" in
    start)   file="$ALERT_START";   backlog="START: payload is running";;
    success) file="$ALERT_SUCCESS"; backlog="SUCCESS: root + seccomp bypassed";;
    fail)    file="$ALERT_FAIL";    backlog="FAIL";;
    *) say "unknown cue '$kind'"; return 2;;
  esac
  say "$backlog"
  [ "${ALERT_MUTE:-0}" = "1" ] && return 0
  [ -f "$file" ] || { say "  (no such sound: $file)"; return 0; }
  # -nodisp: no video window; -autoexit: quit at EOF; backgrounded so the caller
  # keeps polling the device.
  ( ffplay -nodisp -autoexit -loglevel quiet "$file" >/dev/null 2>&1 & ) || true
  return 0
}

# Print a line without the payload's own "PL|" prefix noise.
grepq() { printf '%s' "$1" | grep -qa "$2"; }

cmd_wait() {
  local timeout="${1:-360}"
  local t0=$SECONDS started=0 verdict="" be=""
  # mode = the harness trigger (direct|reboot).  In direct mode the run is NOT
  # supposed to reboot at all, so a boot-id change can only mean the kernel died
  # under it -- treat that as an immediate failure instead of "an ordinary
  # reboot; keep watching", which measured 2026-10-04 12:11 as a full 330 s wait
  # after a panic that happened at 22 s (the rebooting boot's bootreason had not
  # settled to *panic* yet when the first sample was taken).
  local mode="${2:-direct}"
  local last_dump=$SECONDS
  # A panic can NOT be detected by reading ro.boot.bootreason, because that
  # property describes how the CURRENT boot began and therefore still holds the
  # PREVIOUS boot's reason until the device reboots again.  Measured 2026-10-03
  # 00:20 (direct trigger, no reboot): bootreason was still
  # `kernel_panic,oops:_fatal_exception` from the run before, so this watcher
  # shouted FAIL after 8 s, the harness collected a run that was still in
  # progress, and the watch was left permissive.  So: sample the boot id first
  # and only believe a panic reason once the boot id has CHANGED.
  local boot0; boot0="$(adt shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r' || true)"
  say "watching for up to ${timeout}s (no need to touch the watch; boot0=${boot0:0:8})"
  while [ $((SECONDS - t0)) -lt "$timeout" ]; do
    # A short lived `logcat -d` rather than a streaming reader: a kernel panic
    # kills the stream AND clears the RAM log, and the device may come back, so
    # re-querying each tick is what actually survives the failure mode we care
    # about.
    local dump
    dump="$(adt logcat -d -s GhostLock:V 2>/dev/null || true)"

    # The app's LIVE logcat mirror of the payload's stdout dies mid-run
    # (measured 2026-10-04 21:4x: zero PL| lines while the payload was alive and
    # burning CPU, so the watcher sat blind for the whole 330 s).  Asking the app
    # to REPRINT the log file works regardless, because that path is the app's own
    # file read: `--ez dumplog true` appends every line of
    # files/jailbreak/payload.log to logcat as PL|.  Do that every ~30 s so a
    # verdict is still seen without waiting out the timeout.
    if [ $((SECONDS - last_dump)) -ge 30 ]; then
      last_dump=$SECONDS
      adt shell "am start -n $CUE_PKG/.MainActivity --ez dumplog true" >/dev/null 2>&1 || true
      sleep 3
      dump="$(adt logcat -d -s GhostLock:V 2>/dev/null || true)"
    fi

    # NOTE: the payload's stdout mirror does not always make it into logcat
    # before a fast panic (measured 2026-10-04 01:26: the log FILE held 119 lines
    # while logcat held none), so the app's own lines count as "it started" too --
    # they are logged by the app process itself and always reach logcat.
    if [ "$started" = 0 ] && grepq "$dump" 'PL| \|exec .*libghostlock64\|runner finished rc='; then
      started=1
      play start
    fi

    # Verdicts, most authoritative first.  NOTE: the payload's W3 success string
    # was renamed when the beacon started reading the LEADER instead of a thread
    # (main.c: "W3 beacon: THE TASK WE WROTE (the leader) reports seccomp=0").
    # bench.sh's score() was updated with it; this file was not, which made the
    # SUCCESS cue unreachable.
    if grepq "$dump" 'child seccomp fully bypassed'; then verdict=success; break; fi
    if grepq "$dump" 'W3 beacon: THE TASK WE WROTE (the leader) reports seccomp=0'; then verdict=success; break; fi
    if grepq "$dump" 'W3 seccomp bypass failed after\|W3 seccomp clear failed\|W2 failed after\|w2 never rooted'; then
      verdict=fail; break
    fi
    # The payload announces its own end honestly (it prints REBOOT NOW when it
    # cannot restore SELinux, and returns non-zero when it gives up).
    if grepq "$dump" 'SELinux restore through root FAILED\|REBOOT NOW'; then
      verdict=fail; break
    fi

    local bid; bid="$(adt shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r' || true)"
    if [ -n "$bid" ] && [ -n "$boot0" ] && [ "$bid" != "$boot0" ]; then
      be="$(adt shell getprop ro.boot.bootreason 2>/dev/null | tr -d '\r' || true)"
      if [ "$mode" = "direct" ]; then
        say "boot id changed during a DIRECT run (bootreason=${be:-<none>}) -- the kernel died under it"
        verdict=fail; break
      fi
      case "$be" in
        *panic*|*oops*|*BUG*) verdict=fail; break;;
        *) boot0="$bid";;   # an ordinary reboot (e.g. ours); keep watching
      esac
    fi

    sleep 4
  done

  case "$verdict" in
    success) play success;;
    fail)    printf '  bootreason=%s\n' "${be:-?}"; play fail;;
    *)       say "timed out after ${timeout}s with no verdict (started=$started)"
             play fail; return 1;;
  esac
  [ "$verdict" = "success" ] || return 1
  return 0
}

case "${1:-}" in
  play)  shift; play "${1:-}";;
  wait)  shift; cmd_wait "${1:-360}";;
  test)  play start; sleep 3; play success; sleep 4; play fail;;
  *)     sed -n '2,26p' "$0"; exit 2;;
esac
