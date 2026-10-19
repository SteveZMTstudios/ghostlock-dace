#!/system/bin/sh
# magisk-bringup-dev.sh -- runs AS ROOT on dace, over a live ghostlock channel.
#
# WHY THIS FILE EXISTS
#   On 2026-10-10 a session-level Magisk was reached on this device, and the log
#   shows the ONE step every later attempt skipped:
#
#       [*] magisk-shim: applying live sepolicy patch: magiskpolicy --magisk --live
#       [*] magisk-shim: policy reloaded
#       [*] magisk-shim: daemon bring-up via magisk-enable.sh (verified recipe)
#
#   magisk-enable.sh ends in `runcon u:r:magisk:s0 magisk --post-fs-data`.  That
#   domain does NOT exist in the stock dace policy -- it is created by applying
#   Magisk's own sepolicy rules.  Without the patch the runcon fails with
#   "Could not set context to u:r:magisk:s0: Invalid argument" and magiskd never
#   starts.  That is exactly what happened on 2026-10-12 13:44, when the enable
#   script was run by hand.
#
#   So the order is: runtime -> magiskpolicy --magisk --live -> enable script.
#
# Runs while permissive (the ghostlock window): magiskpolicy --live and the
# unlabeled-artefact relabels both require it.
set -u

SRC=${SRC:-/data/local/tmp/mstg}
H=${GHOSTLOCK_MAGISK_HOME:-/data/adb/magisk}
MT=/debug_ramdisk
LOG=/data/local/tmp/magisk-bringup.log

exec >>"$LOG" 2>&1
echo "==================== bringup $(date '+%H:%M:%S') uid=$(id -u) enforce=$(getenforce) attr=$(cat /proc/self/attr/current 2>/dev/null) ===================="

if [ "$(id -u)" != "0" ]; then
  echo "!! not root -- refusing"
  exit 1
fi

# ---------------------------------------------------------------- 1. runtime
echo "--- (1) deploy runtime $SRC -> $H ---"
mkdir -p "$H" || { echo "!! cannot mkdir $H"; exit 1; }
for f in magisk magisk32 magiskpolicy busybox stub.apk init-ld util_functions.sh \
         app_functions.sh magiskboot magiskinit; do
  [ -f "$SRC/$f" ] && cp -f "$SRC/$f" "$H/$f"
done
chmod 755 "$H"/magisk "$H"/magisk32 "$H"/magiskpolicy "$H"/busybox "$H"/init-ld 2>/dev/null
chmod 644 "$H"/stub.apk "$H"/util_functions.sh "$H"/app_functions.sh 2>/dev/null
chmod 700 /data/adb 2>/dev/null
echo "[layout] $H: $(ls "$H" 2>/dev/null | tr '\n' ' ')"

# The enable script resolves its runtime name through $H/magisk; on a 32-bit-only
# userspace the shipped `magisk` IS the 32-bit one, so record it explicitly.
echo magisk >"$H/.ghostlock_bin"

# 2. THE MISSING STEP -----------------------------------------------------
echo "--- (2) sepolicy: magiskpolicy --magisk --live ---"
if "$H/magiskpolicy" --magisk --live; then
  echo "policy reloaded"
else
  echo "!! magiskpolicy --live FAILED rc=$?"
fi
echo "[check] magisk domain now present? $(grep -c 'magisk' /sys/fs/selinux/policy_capabilities 2>/dev/null)"
# A direct probe: can a process actually set the domain now?
if command -v runcon >/dev/null 2>&1; then
  echo "[check] runcon u:r:magisk:s0 true -> $(runcon u:r:magisk:s0 /system/bin/true 2>&1; echo rc=$?)"
fi

# 3. the verified bring-up -------------------------------------------------
echo "--- (3) magisk-enable.sh ---"
EN="$SRC/magisk-enable.sh"
[ -f "$EN" ] || EN="$SRC/dev-magisk-enable.sh"
GHOSTLOCK_MAGISK_HOME="$H" sh "$EN"
echo "[enable] rc=$?"

# 4. verdict ---------------------------------------------------------------
echo "--- (4) verdict ---"
echo "magiskd: $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr '\n' '|')"
echo "magisk -v: $(MAGISKTMP=$MT "$H/magisk" -v 2>&1)"
echo "magisk su -c id: $(MAGISKTMP=$MT "$H/magisk" su -c 'id' 2>&1)"
echo "bare su: $(su -c 'id' 2>&1 | head -1)"
echo "== bringup done $(date '+%H:%M:%S') =="
