#!/bin/bash
# magisk-up.sh -- phase 2, host side.  Run this ON A WINDOW THE HUNT ALREADY WON.
#
#   work/magisk-up.sh [bin]        # bin defaults to gl211
#
# Why this shape (correcting a wrong design): the manager's /data/app directory
# does not survive the panic reboots the hunt needs, but a HIT does not panic.
# Installing the manager "before every attempt" would make the scheme depend on
# the corruption instead of avoiding it.  So the order is
#   hunt -> HIT (window open, device stable) -> install manager HERE -> magiskd.
#
# Refuses to do anything unless the window is provably live: `.gllive` held, `su`
# present, and `doors open` in gl.out.  It never touches a partition.
set -o pipefail
export MSYS_NO_PATHCONV=1
ROOT="E:/Users/Documents/Agent Workspace/security-audit/work"
BIN="${1:-gl211}"

SER="${ANDROID_SERIAL:-}"
[ -n "$SER" ] || SER="$(adb devices -l 2>/dev/null | awk '/ device /{print $1}' | head -1)"
[ -n "$SER" ] || { echo "REFUSING: no adb device" >&2; exit 5; }
export ANDROID_SERIAL="$SER"
[ "$(timeout 20 adb shell getprop ro.product.device 2>/dev/null | tr -d '\r')" = "dace" ] \
  || { echo "REFUSING: not dace" >&2; exit 5; }
sh_() { timeout 90 adb shell "$1" 2>&1 | tr -d '\r'; }

# ---- is the window provably live? ----------------------------------------
# The artefacts are NOT evidence: .gllive/su/gl.out survive a closed window (the
# flock is released when the listener dies, but the FILES stay), so `ls` on them
# passes even with enforcing back on -- I nearly shipped that as the liveness
# test.  The only real test is a round trip through the channel: run `id` on the
# far side and require uid 0.
LIVE="$(sh_ "cd /data/local/tmp && ./$BIN --connect -c 'id' 2>&1" | head -2)"
case "$LIVE" in
  *"uid=0"*) echo "window: LIVE   ($(echo "$LIVE" | tr '\n' ' '))" ;;
  *) echo "REFUSING: no live window -- the channel did not answer uid=0." >&2
     echo "          got: $(echo "$LIVE" | tr '\n' ' ')" >&2
     echo "          run:  BIN=$BIN bash $ROOT/hunt.sh 6" >&2
     exit 6 ;;
esac

# ---- unlock state: an install at BFU is not the same experiment -----------
UNLOCK_OUT="$(bash "$ROOT/unlock-state.sh" 2>&1)"; UNLOCK_RC=$?
echo "unlock: $(printf '%s\n' "$UNLOCK_OUT" | head -1)"
if [ "$UNLOCK_RC" != "0" ]; then
  echo "REFUSING: device is BFU.  CE is unavailable, so a manager install here is" >&2
  echo "          not the same experiment (and may not even take). Ask the operator" >&2
  echo "          to unlock, then re-run.  The window stays open meanwhile." >&2
  exit 8
fi

# ---- 1. the manager: CHECK, never silently repair -------------------------
# Steve, 2026-10-05: "magisk 自己消失就是很奇怪的... 我们应该不让它消失才对，而不是
# 想着重装它."  He is right, and the previous version of this script did exactly
# the wrong thing.  Default behaviour is therefore REPORT ONLY: if the manager is
# missing that is a FINDING about the device, not a condition to paper over.
#
# `--install` is a deliberate, separately-taken action.  It is followed by `sync`
# because the loss mechanism is now identified: pstore shows f2fs doing
# recover_data/recover_inode and landing on an old checkpoint at EVERY boot after
# a panic -- f2fs rolls back to its last checkpoint after an unclean shutdown, so
# anything created after that checkpoint (a just-installed app) is gone.  `sync`
# forces a checkpoint, which is the durability half of the fix; the other half is
# not panicking.
HOST_APK="$ROOT/../Magisk-v30.7.apk"
HOST_SHA="$(sha256sum "$HOST_APK" | cut -d' ' -f1)"
INSTALL=0
[ "${2:-}" = "--install" ] && INSTALL=1

APK_BEFORE="$(sh_ 'pm path com.topjohnwu.magisk 2>/dev/null | sed "s/^package://"')"
echo "manager before: [${APK_BEFORE:-<none>}]"
if [ -n "$APK_BEFORE" ]; then
  echo "  stat   : $(sh_ "ls -la '$APK_BEFORE' 2>&1")"
  echo "  sha256 : $(sh_ "toybox sha256sum '$APK_BEFORE' 2>/dev/null | cut -d' ' -f1")"
fi

if [ "$INSTALL" = "1" ]; then
  echo "--- installing the manager (explicit --install) ---"
  timeout 300 adb install -r "$HOST_APK" 2>&1 | tail -2
  echo "--- sync: force an f2fs checkpoint so the install survives a hard reset ---"
  sh_ 'sync' >/dev/null
  echo "  sync rc=$?"
fi

DEV_APK="$(sh_ 'pm path com.topjohnwu.magisk 2>/dev/null | sed "s/^package://"')"
if [ -z "$DEV_APK" ]; then
  echo "FINDING: the manager package is ABSENT." >&2
  echo "  do NOT re-run with --install before deciding whether this is the thing to fix:" >&2
  echo "  the disappearance is the anomaly (Steve).  Capture it first:" >&2
  echo "    device side: sh /data/local/tmp/pkg-watch.sh &   (samples pm path / apk sha / packages.xml)" >&2
  exit 9
fi
DEV_SHA="$(sh_ "toybox sha256sum '$DEV_APK' 2>/dev/null | cut -d' ' -f1")"
echo "host  sha256 = $HOST_SHA"
echo "device sha256 = $DEV_SHA   ($DEV_APK)"
[ "$HOST_SHA" = "$DEV_SHA" ] || { echo "REFUSING: installed apk is not byte-identical to the host copy" >&2; exit 7; }

# ---- 2. bring magiskd up and open the su gate ----------------------------
# dev-magisk-enable.sh is the VERIFIED recipe (rationale in glstage.sh's header):
#   tmpfs at /debug_ramdisk, runtime + stub.apk on its ROOT,
#   daemon started via `--post-fs-data` -- the ONLY path that runs
#   preserve_stub_apk(), without which check_orig() calls the official manager a
#   signature mismatch and uninstalls it --
#   and su policy Allow = 2, because v30.7's enum is
#   SuPolicy { Query=0, Deny=1, Allow=2, Restrict=3 } (NOT the old 0/1).
adb push "$ROOT/dev-magisk-enable.sh" /data/local/tmp/magisk-enable.sh >/dev/null 2>&1
sh_ 'chmod 755 /data/local/tmp/magisk-enable.sh' >/dev/null
echo "--- phase 2 on the device ---"
sh_ "cd /data/local/tmp && ./$BIN --connect -c /data/local/tmp/magisk-enable.sh"

# ---- 3. the decisive check: su from a real uid 2000 caller ---------------
# NOTE: our own file channel is DEAF once enforcing is back (its root child
# lives in u:r:kernel:s0 and cannot exec), so read the log through adb, not
# through the channel.
echo "--- su from adb shell (uid 2000) ---"
timeout 90 adb shell "MAGISKTMP=/debug_ramdisk /debug_ramdisk/magisk su -c 'id; getenforce' 2>&1; echo rc=\$?" | head -6
echo "--- magiskd log tail ---"
timeout 60 adb shell 'tail -8 /cache/magisk.log'
