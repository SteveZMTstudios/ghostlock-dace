#!/usr/bin/env bash
# Retry the acceptance test until the exploit opens a window, then require the
# handoff to complete.  A miss is cheap: with the witness gate off and
# MAX_ATTEMPTS=1 a shallow miss either panics (reboot, which this script does
# anyway) or just ends, so we simply take another sample.
set -u
cd "$(dirname "$0")"
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
N="${1:-3}"
for n in $(seq 1 "$N"); do
  echo "################ attempt $n/$N ################"
  bash verify-onetap.sh 2>&1 | tail -62
  if timeout 20 adb $SER shell 'ps -A -o NAME 2>/dev/null | grep -q magiskd' 2>/dev/null; then
    echo "################ magiskd UP after attempt $n -- ACCEPTED ################"
    exit 0
  fi
  echo "################ attempt $n did not reach a Magisk session ################"
done
echo "################ no Magisk session in $N attempts ################"
exit 1
