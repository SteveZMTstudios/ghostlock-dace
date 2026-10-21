#!/usr/bin/env bash
# ONE full round, foreground: clean boot -> idle -> (verify AFU) -> start Shizuku
# -> fire -> verdict.
#
# POSTBOOT_WAIT is not decoration: hot.sh documents that this watch's post-boot
# storm (deferred app starts, sync, services) runs for minutes and firing inside
# it costs the first walk.  The 2026-10-20 s1 success sat idle 180 s first; the
# rounds that only waited for boot_completed all lost at W2.
#
# The unlock step only READS state (dumpsys user).  It never pokes the screen:
# "screen must not be forced on" is a standing rule.
#   usage: one-shizuku-round.sh <tag> [postboot_wait_seconds]
export MSYS_NO_PATHCONV=1
set -u
P=io.github.ghostlock.dace
TAG="${1:?usage: one-shizuku-round.sh <tag> [postboot_wait]}"
WAIT="${2:-180}"
W="E:/Users/Documents/Agent Workspace/security-audit/work"

adb reboot >/dev/null 2>&1
sleep 40
n=0
while [ $n -lt 20 ]; do
  B=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')
  [ "$B" = "1" ] && break
  sleep 5; n=$((n+1))
done
if [ "$B" != "1" ]; then echo "VERDICT $TAG ABORT (no boot_completed)"; exit 3; fi

echo "[info] idle ${WAIT}s (post-boot storm)"; sleep "$WAIT"
U=$(adb shell "dumpsys user 2>/dev/null | grep -m1 'Unlock time'" | tr -d '\r')
echo "[info] AFU: ${U:-<empty>}"
case "$U" in *[0-9]*) ;; *) echo "VERDICT $TAG ABORT (not user-unlocked)"; exit 4;; esac

bash "$W/shizuku-start.sh" >/dev/null 2>&1
bash "$W/run-round.sh" "$TAG" shizuku >/dev/null 2>&1

L="$W/live-$TAG.log"
if grep -aq "handoff: ok=true" "$L" 2>/dev/null; then
  echo "VERDICT $TAG WIN"
  grep -a "su -c id -> rc=0" "$L" | tail -1
else
  echo "VERDICT $TAG LOSS"
  grep -aE "cpu pair|Write 1 complete|W2: cred attempt|witness: worker forked|handoff|DEVICE DOWN" "$L" \
    | sed 's/^.*GL| //' | tail -8
fi
