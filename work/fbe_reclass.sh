#!/usr/bin/env bash
# fbe_reclass.sh <log>   -- re-derive a trial verdict from an existing log.
#
# Used to validate the corrected classifier against logs recorded by the buggy
# one (2026-09-30: "[+] SELinux permissive" never matched because the log line
# carries ANSI colour codes, and `d 'ls ...'` was not a shell call, so finished
# trials were mislabelled root-under-enforcing even though `su` answered 0).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/dev.sh"
LOG="$1"
ds() { adb -s "$S" shell "$@" 2>/dev/null; }

ALIVE=0
adb devices 2>/dev/null | grep -q "^${S}[[:space:]]*device$" && ALIVE=1
PERM=$(grep -ac 'SELinux permissive' "$LOG" 2>/dev/null || true)
ROUTES=$(grep -ac 'mcast route won' "$LOG" 2>/dev/null || true)
R2=$(grep -ao 'second write routed=[0-9]*' "$LOG" | tail -1)
ROOTMARK=$(grep -ac 'GLROOT' "$LOG" 2>/dev/null || true)
UIDLINE=$(grep -ao 'uid=0(root)' "$LOG" | tail -1)
ENFA=""; SOCK=""; SU=""
if [ "$ALIVE" = "1" ]; then
  ENFA=$(denforce)
  SOCK=$(ds 'ls /data/local/tmp/glroot.sock 2>/dev/null' | tr -d '\r')
  SU=$(timeout 25 adb -s "$S" shell "/data/local/tmp/su -c 'echo GLCHECK:\$(id -u)' 2>/dev/null" \
       | tr -d '\r' | grep -ao 'GLCHECK:[0-9]*' | tail -1 | cut -d: -f2)
fi
VERDICT="W1-failed"
[ "$PERM" = "1" ] && VERDICT="permissive-only"
[ "$ROOTMARK" != "0" ] && [ "$ENFA" != "0" ] && VERDICT="root-under-enforcing"
[ -n "$SOCK" ] && [ "$SU" = "0" ] && VERDICT="ROOT"
[ "$ALIVE" = "0" ] && VERDICT="CRASH"

printf '%-14s verdict=%-20s enforce=%-3s perm=%s routes=%s %-22s root_mark=%s sock=%s su=%s uid0line=%s\n' \
  "$(basename "$LOG")" "$VERDICT" "${ENFA:--}" "$PERM" "$ROUTES" "${R2:-second_write=-}" \
  "$ROOTMARK" "${SOCK:-none}" "${SU:--}" "${UIDLINE:-none}"
