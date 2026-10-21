#!/usr/bin/env bash
# ONE full round, foreground, any route: clean boot -> idle -> AFU gate
# -> (start Shizuku only for the shell route) -> fire -> verdict.
#   usage: one-round.sh <tag> <shizuku|app> [postboot_wait_seconds]
#
# POSTBOOT_WAIT and the AFU gate are load-bearing, not decoration: the 2026-10-20
# s1 success sat idle 180 s before firing, and every round that fired straight
# after boot_completed lost at W2.  hot.sh: "the post-boot storm ... can run for
# minutes, and firing inside it costs the first walk".
export MSYS_NO_PATHCONV=1
set -u
P=io.github.ghostlock.dace
TAG="${1:?usage: one-round.sh <tag> <shizuku|app> [wait]}"
ROUTE="${2:?usage: one-round.sh <tag> <shizuku|app> [wait]}"
WAIT="${3:-180}"
W="E:/Users/Documents/Agent Workspace/security-audit/work"
L="$W/live-$TAG.log"

adb reboot >/dev/null 2>&1
sleep 40
n=0
while [ $n -lt 20 ]; do
  B=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
  [ "$B" = "1" ] && break
  sleep 5; n=$((n+1))
done
if [ "$B" != "1" ]; then echo "VERDICT $TAG ABORT (no boot_completed)"; exit 3; fi

echo "[info] idle ${WAIT}s"; sleep "$WAIT"
U=$(adb shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'" | tr -d '\r')
echo "[info] AFU: ${U:-<empty>}"
case "$U" in *[0-9]*) ;; *) echo "VERDICT $TAG ABORT (not user-unlocked)"; exit 4;; esac

[ "$ROUTE" = "shizuku" ] && bash "$W/shizuku-start.sh" >/dev/null 2>&1
bash "$W/run-round.sh" "$TAG" "$ROUTE" >/dev/null 2>&1

if grep -aqE "handoff: ok=true|magisk:s0" "$L" 2>/dev/null; then
  echo "VERDICT $TAG WIN"
  grep -aE "su -c id -> rc=0|magisk:s0" "$L" | tail -2
else
  echo "VERDICT $TAG LOSS"
  grep -aE "cpu pair|Write 1 complete|W1: SELinux|W2: cred attempt|handoff|DEVICE DOWN|Seccomp" "$L" \
    | sed 's/^.*GL| //' | tail -8
fi
