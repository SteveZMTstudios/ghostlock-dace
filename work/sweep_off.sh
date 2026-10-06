#!/bin/bash
# Sweep GHOSTLOCK_MCAST_OFF across candidate values, one boot/run per value.
# Each run panics the box, so we wait for it to come back and read getenforce.
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.." || exit 1
BIN=gl_dace41
OUT=work/sweep_off_results.txt
: > "$OUT"

run_one() {
  local off="$1"
  echo "=== off=$off $(date +%H:%M:%S)" | tee -a "$OUT"
  # make sure the device is up
  adb wait-for-device >/dev/null 2>&1
  adb shell "getprop sys.boot_completed" 2>/dev/null | tr -d '\r' >> "$OUT"
  adb shell "cd /data/local/tmp && GHOSTLOCK_MCAST_OFF=$off ./$BIN --w1-only > /data/local/tmp/sweep_off.log 2>&1" >/dev/null 2>&1
  # the panic kills adb; wait for recovery
  sleep 5
  adb wait-for-device >/dev/null 2>&1
  sleep 25
  local enf
  enf=$(adb shell "getenforce" 2>/dev/null | tr -d '\r')
  echo "off=$off getenforce=$enf" | tee -a "$OUT"
  # pull the last mcast line from the run log
  adb shell "grep -a 'mcast route' /data/local/tmp/sweep_off.log | tail -3" 2>/dev/null | tr -d '\r' >> "$OUT"
  if [ "$enf" = "Permissive" ]; then
    echo "!!! SUCCESS at off=$off" | tee -a "$OUT"
    return 0
  fi
  return 1
}

for off in 0x00 0x20 0x40 0x60 0x80 0xA0 0xC0 0xE0 0x100 0x120 0x140 0x160 0x180 0x1A0 0x1C0 0x1E0 0x200 0x220 0x240; do
  if run_one "$off"; then
    break
  fi
done
echo "=== sweep done $(date +%H:%M:%S)" | tee -a "$OUT"
