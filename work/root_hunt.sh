#!/bin/bash
# Iterate the FULL GhostLock chain (W1 -> W2 cred=init_cred -> W3) until the
# device reports root.  gl_dace44 has demonstrably landed permissive before, so
# the binary is treated as proven and never rebuilt here; each failed attempt
# costs one recoverable reboot (~40 s) and the device comes back Enforcing.
#
# usage: bash root_hunt.sh [max_attempts]   (default 6)
set -o pipefail
export MSYS_NO_PATHCONV=1

MAX=${1:-6}
WORK="E:/Users/Documents/Agent Workspace/security-audit/work"
BIN="E:/Users/Documents/Agent Workspace/security-audit/work/tools/ghostlock-app/gl_dace44"
LOG="$WORK/root_hunt"
mkdir -p "$LOG"

adb push "$BIN" /data/local/tmp/gl_full >/dev/null 2>&1
adb shell "chmod 755 /data/local/tmp/gl_full; sync" >/dev/null 2>&1

wait_device() {
  adb wait-for-device >/dev/null 2>&1
  # adbd answers before the framework is up; give init a moment
  for _ in $(seq 1 30); do
    U=$(adb shell cat /proc/uptime 2>/dev/null | tr -d '\r')
    [ -n "$U" ] && return 0
    sleep 2
  done
  return 1
}

enforce() { adb shell cat /sys/fs/selinux/enforce 2>/dev/null | tr -d '\r'; }

for i in $(seq 1 "$MAX"); do
  echo "================= attempt $i/$MAX $(date +%H:%M:%S) ================="
  wait_device || { echo "device never came back"; exit 2; }
  E=$(enforce)
  UP=$(adb shell cat /proc/uptime 2>/dev/null | tr -d '\r' | cut -d. -f1)
  echo "uptime=${UP}s enforce=$E"

  if [ "$E" != "1" ]; then
    echo "*** device is already PERMISSIVE (leftover from a previous run) ***"
  fi

  echo "--- running full chain ---"
  timeout 260 adb shell "cd /data/local/tmp && ./gl_full 2>&1" > "$LOG/try$i.log" 2>&1
  RC=$?
  echo "rc=$RC"
  grep -aE "W1|W2|W3|cred|root|permissive|PERMISSIVE|panic|won|LANDED" \
      "$LOG/try$i.log" | tail -12

  if ! wait_device; then
    echo "*** device gone (panic) -> rebooting cycle ***"
    sleep 25
    continue
  fi

  # did we end up root?  the rooted child parks, so probe from a fresh shell
  E2=$(enforce)
  echo "post-run enforce=$E2"
  if [ "$E2" != "1" ]; then
    echo "=== LANDED PERMISSIVE; chain had a chance to reach W2/W3 ==="
    grep -aE "We Are Root|rooted|uid=0|W3" "$LOG/try$i.log" | tail -8
  fi
  sleep 8
done
echo "================= done ================="
for f in "$LOG"/try*.log; do
  echo "--- $f ---"
  grep -aE "permissive|PERMISSIVE|We Are Root|rooted|uid=0" "$f" | tail -4
done
