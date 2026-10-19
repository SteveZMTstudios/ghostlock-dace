#!/usr/bin/env bash
# =============================================================================
# afu-magisk-1012.sh -- one clean boot -> exploit -> session Magisk.
#
# Step 1: run the round157 configuration (fresh arm + the five switches) and
#         wait for the harness verdict.  Anything but DOORS-OPEN aborts.
# Step 2: on that LIVE root channel, stage Magisk 30.7 (32-bit, the only shape
#         this device can run: arm32 userspace, no /system/bin/linker64) into
#         /data/adb/magisk and run work/dev-magisk-enable.sh as root.
#         The script is a runtime re-creation of MagiskInit::setup_tmp() +
#         patch_ro_root(); see its own header for why each piece matters.
# Step 3: verdict = magiskd alive, `magisk -v` -> 30.7:MAGISK:R,
#         `magisk su -c id` -> uid=0 ... context=u:r:magisk:s0.
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
BIN="${BIN:-gl237}"
ASSETS="magisk-runtime/30.7-armeabi-v7a/files"
KEY='GHOSTLOCK_LOCK_MM=1;GHOSTLOCK_WITNESS_GATE=0;GHOSTLOCK_MAX_ATTEMPTS=1;GHOSTLOCK_SKIP_FINAL_EXEC=1;GHOSTLOCK_SKIP_W2B=1'

sh_() { timeout 60 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }

echo "===== boot ($(date '+%H:%M:%S')) ====="
bi_before="$(timeout 10 adb $SERIAL shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')"
timeout 60 adb $SERIAL reboot >/dev/null 2>&1
# Wait for a DIFFERENT boot_id -- see rate-1012.sh: `boot_completed` can still
# read the stale "1" from the boot that is on its way out.
bi_after=""
for w in $(seq 1 72); do
  sleep 5
  b="$(timeout 5 adb $SERIAL shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')"
  bi_after="$(timeout 5 adb $SERIAL shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')"
  [ "$b" = "1" ] && [ -n "$bi_after" ] && [ "$bi_after" != "$bi_before" ] && break
done
if [ -z "$bi_after" ] || [ "$bi_after" = "$bi_before" ]; then
  echo "[fatal] boot_id did not change (before=$bi_before after=$bi_after)"; exit 8
fi
echo "[boot] ${bi_before:0:8} -> ${bi_after:0:8}"
sleep 10
adb $SERIAL push "tools/ghostlock-app/$BIN" "/data/local/tmp/$BIN" >/dev/null 2>&1
# WITHOUT this the payload is 0666 and run.sh dies with
#   "./run.sh[6]: ./gl237: can't execute: Permission denied"
# and the verdict comes back log_ok=0 / walk_won=0, which looks like an
# exploit failure but is a staging failure.  (Cost one cycle, 2026-10-12 10:2x.)
sh_ "chmod 755 /data/local/tmp/$BIN; ls -l /data/local/tmp/$BIN"

echo "===== exploit ($(date '+%H:%M:%S')) ====="
line="$(EXTRA_KV="$KEY" UNLOCK_PIN="${UNLOCK_PIN:-8848}" BIN="$BIN" WAIT="${WAIT:-300}" \
        bash afu-shot.sh fresh 2>&1 | grep -aE '^\[verdict\]' | tail -1)"
echo "$line"
case "$line" in
  *result=DOORS-OPEN*) echo "[ok] doors open -- going for the Magisk handoff" ;;
  *) echo "[abort] no doors this shot (this is the known lottery); re-run" ; exit 9 ;;
esac

echo "===== staging Magisk 30.7 assets ====="
sh_ "rm -rf /data/local/tmp/mstg && mkdir -p /data/local/tmp/mstg" >/dev/null
for f in magisk magisk32 magiskinit magiskpolicy stub.apk busybox init-ld util_functions.sh; do
  [ -f "$ASSETS/$f" ] && timeout 60 adb $SERIAL push "$ASSETS/$f" "/data/local/tmp/mstg/$f" >/dev/null 2>&1 && echo "  pushed $f"
done
timeout 60 adb $SERIAL push dev-magisk-enable.sh /data/local/tmp/mstg/dev-magisk-enable.sh >/dev/null 2>&1
sh_ "chmod 755 /data/local/tmp/mstg/*"

echo "===== running the shim over the live root channel ====="
# GHOSTLOCK_HOME is exported here because gl237's own shim already does it; this
# is belt-and-braces so the handoff does not depend on the shim body.
sh_ "export GHOSTLOCK_HOME=/data/local/tmp/glh; \
     su -c 'mkdir -p /data/adb/magisk /debug_ramdisk/.magisk/busybox && cp -f /data/local/tmp/mstg/magisk /data/local/tmp/mstg/magisk32 /data/local/tmp/mstg/magiskinit /data/local/tmp/mstg/magiskpolicy /data/local/tmp/mstg/stub.apk /data/local/tmp/mstg/busybox /data/local/tmp/mstg/init-ld /data/local/tmp/mstg/util_functions.sh /data/adb/magisk/ && echo staged_ok && ls -l /data/adb/magisk'" | tail -14

echo "===== dev-magisk-enable.sh ====="
sh_ "export GHOSTLOCK_HOME=/data/local/tmp/glh; \
     su -c 'sh /data/local/tmp/mstg/dev-magisk-enable.sh' 2>&1" | tee /tmp/magisk-enable.out | tail -45

echo "===== verdict ====="
sh_ "export GHOSTLOCK_HOME=/data/local/tmp/glh; \
     echo -n 'magisk -v: '; su -c 'MAGISKTMP=/debug_ramdisk /data/adb/magisk/magisk -v' 2>&1; \
     echo -n 'magisk su: '; su -c 'MAGISKTMP=/debug_ramdisk /data/adb/magisk/magisk su -c id' 2>&1; \
     echo -n 'magiskd: '; ps -A -o PID,USER,NAME 2>/dev/null | grep -i magiskd | tr '\n' '|'"
