#!/usr/bin/env bash
# Robust adb helper for the dace (TicWatch Pro 5) exploit work.
#   usage:  . ./dev.sh && dreboot && dwait && drun "./gl --w1-only"
#
# Lessons learned the hard way:
#   1) NEVER call `adb -s $S reboot` before the device is back -- after an exploit
#      panic the device is absent and the command fails, which desynchronises the
#      whole wait/step sequence.
#   2) `adb reboot` RETURNS BEFORE THE DEVICE GOES DOWN.  Polling
#      sys.boot_completed right after it can therefore read the PREVIOUS boot's
#      `1` and hand the exploit a machine that is about to restart.  That is not
#      a theory: it produced a bogus "CRASH" trial on 2026-09-30.  dreboot
#      snapshots the boot id, and dwait refuses to return until that id has
#      CHANGED and the framework reports boot_completed=1.
#   3) Give the framework a few extra seconds after boot_completed: the exploit's
#      heap spray is measurably more fragile while the system is still settling.
export MSYS_NO_PATHCONV=1
: "${DACE_SERIAL:=C101X36101815}"
S="$DACE_SERIAL"

d()        { adb -s "$S" "$@"; }
dbootid()  { adb -s "$S" shell 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' 2>/dev/null | tr -d '\r\n'; }
dstate()   { adb -s "$S" shell 'dumpsys user 2>/dev/null | grep -m1 "State:"' 2>/dev/null | tr -d '\r' | tr -s ' '; }
denforce() { adb -s "$S" shell cat /sys/fs/selinux/enforce 2>/dev/null | tr -d '\r'; }

# Snapshot the current boot id, then ask for a reboot.  Caller MUST dwait.
dreboot()  { DACE_PREV_BOOTID="$(dbootid)"; adb -s "$S" reboot 2>/dev/null || true; }

dwait() {
  adb wait-for-device 2>/dev/null
  adb -s "$S" wait-for-device 2>/dev/null
  for i in $(seq 1 75); do
    local cur; cur="$(dbootid)"
    if [ -n "$cur" ] && [ "$cur" != "$DACE_PREV_BOOTID" ] && \
       [ "$(adb -s "$S" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]; then
      sleep "${DACE_SETTLE:-8}"
      return 0
    fi
    sleep 4
  done
  return 1
}

dclean() { adb -s "$S" shell "ps -A -o PID,NAME 2>/dev/null | grep -E 'gl[0-9][0-9]|ghostleaf' | awk '{print \$1}' | xargs -r kill -9 2>/dev/null; rm -f /data/local/tmp/.gl_pwned /data/local/tmp/.gl_sh /data/local/tmp/.gl_uid" 2>/dev/null; }
drun()   { timeout 190 adb -s "$S" shell "cd /data/local/tmp && $*" 2>&1; }

# Push a binary and PROVE the copy is intact.  `adb push` returned success and
# the right byte count while leaving a file whose sha256 differed from the
# host's (2026-09-30); the corrupted copy still executed but exited instantly
# with no output at all, which then read as "the exploit ran and produced no
# root" across three injection rounds.  Verify the hash, retry once.
#   dpush <host-file> <device-path>
dpush() {
  local src="$1" dst="$2" want got
  want="$(sha256sum "$src" | cut -d' ' -f1)"
  for attempt in 1 2; do
    adb -s "$S" push "$src" "$dst" >/dev/null 2>&1 || true
    adb -s "$S" shell "chmod 755 $dst" >/dev/null 2>&1
    got="$(adb -s "$S" shell "sha256sum $dst 2>/dev/null" | tr -d '\r' | cut -d' ' -f1)"
    if [ "$got" = "$want" ]; then
      echo "dpush: $dst ok ($want)"
      return 0
    fi
    echo "dpush: $dst hash mismatch (want $want got ${got:-none}), retry $attempt"
  done
  echo "dpush: FAILED for $dst"
  return 1
}
