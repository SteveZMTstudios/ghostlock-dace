#!/usr/bin/env bash
# =============================================================================
# win-grab.sh -- GRAB A WIN THE MOMENT IT HAPPENS, and load Magisk through the
# payload's own root file channel.
#
# WHY.  "doors open" == root, NOT Magisk.  The payload's OWN post-root handoff
# never runs on this device: its first act is to write .ghostlock_ksu.log, and
# that file is never created, because the kernel-domain child cannot
# execl("/system/bin/sh") (main.c:3613).  Measured 2026-10-09 22:19: a run hit
# `[GLROOT] payload: doors open` + `root channel USABLE` and still had no `su`.
#
# The payload DOES leave a root channel a non-root process can drive -- plain
# file I/O (.glreq/.glout/.glstate, main.c gl_file_channel_loop), which SELinux
# does not block the way it blocks a socket.  So the missing step is: run the
# shim through it, FAST -- the same run that opened the door also damaged the PI
# tree and the kernel panics seconds-to-minutes later, so a 15 s-cadence checker
# misses the window (it did at 22:19).
#
# Harness-side twin of ExploitService.runHandoffViaChannel(): same shim, same
# env -- a win here validates the command the APP runs.
#
# Safety: /data only.  Never reboots.
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
BUDGET_S="${BUDGET_S:-3000}"
DEV=win-grab-dev
LOG="wingrab-$(date '+%m%d_%H%M%S').log"
sh_() { timeout 25 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }

{
  echo "########## win-grab  start $(date '+%H:%M:%S')  budget=${BUDGET_S}s ##########"
  for f in glprobe.sh wingrab.sh; do
    timeout 60 adb $SERIAL push "$DEV/$f" "/data/local/tmp/.$f" 2>&1 | tr -d '\r' | tail -1
    sh_ "chmod 755 /data/local/tmp/.$f" >/dev/null
  done

  t0=$(date +%s); probes=0
  while :; do
    now=$(date +%s); left=$((BUDGET_S - (now - t0)))
    [ "$left" -le 0 ] && { echo "[!] budget spent after $probes probes, no win"; break; }
    # A panic mid-hunt takes adb away for ~a minute.  Offline is NOT an answer
    # to report -- it must be a quiet wait, or this loop hammers adb exactly when
    # the shot driver needs it (the loader runaway on the plugin table is the
    # fastest way to make the very thing being measured fail).
    if [ "$(timeout 5 adb $SERIAL get-state 2>/dev/null | tr -d '\r')" != "device" ]; then
      echo "[.] $(date '+%H:%M:%S') device offline (panic reboot?) -- waiting"
      timeout 180 adb $SERIAL wait-for-device >/dev/null 2>&1
      sleep 8
      continue
    fi
    probes=$((probes + 1))
    out="$(sh_ "sh /data/local/tmp/.glprobe.sh id")"
    case "$out" in
      *"not found"*|*"error:"*|*"offline"*)
        echo "[.] $(date '+%H:%M:%S') adb dropped mid-probe -- waiting"
        timeout 180 adb $SERIAL wait-for-device >/dev/null 2>&1
        sleep 8 ;;
      *__NOANSWER*|*__NOWRITE*|"") sleep 12 ;;          # no listener yet: idle
      *uid=0*)
        echo "[+] $(date '+%H:%M:%S') ROOT CHANNEL ANSWERED: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-120)"
        echo "########## running the Magisk shim through the channel ##########"
        s="$(sh_ "sh /data/local/tmp/.glprobe.sh 'sh /data/local/tmp/.wingrab.sh'")"
        echo "--- shim transcript (via channel) ---"
        printf '%s\n' "$s"
        echo "--- host-side live check ---"
        sh_ 'ps -A -o PID,USER,NAME 2>/dev/null | grep -E "magiskd|magisk" | head'
        sh_ '/data/local/tmp/su -c "id; getenforce" 2>&1; echo rc=$?'
        sh_ 'MAGISKTMP=/debug_ramdisk /debug_ramdisk/magisk -v 2>&1; echo rc=$?'
        echo "########## win-grab DONE $(date '+%H:%M:%S') ##########"
        exit 0 ;;
      *) echo "[?] $(date '+%H:%M:%S') channel answered non-root: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-100)"; sleep 1 ;;
    esac
  done
} 2>&1 | tee "$LOG"
echo "LOGFILE=$LOG"
