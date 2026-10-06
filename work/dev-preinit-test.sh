#!/system/bin/sh
# dev-preinit-test.sh -- create the PREINIT block device node that magiskinit
# normally makes, then verify env_check goes to 0.
#
# WHY: the Magisk app shows "Requires additional setup" whenever
#   $MAGISKTMP/.magisk/device/preinit  is not a BLOCK device
# (scripts/app_functions.sh :: env_check returns 2 for versionCode >= 25210).
# That is the app's EnvFixDialog code 2 -- "No rules block, module policy not
# loaded" -- and it is exactly what we were hitting.
#
# WHERE: native/src/core/mount.rs :: find_preinit_device() picks, in order,
# Data/Cache/Klogdump/Metadata/Persist, and takes /data ONLY for
# EncryptType::None or ::File.  This device reports ro.crypto.type=file but
# ro.crypto.metadata.enabled=true, i.e. EncryptType::Metadata, so /data is
# EXCLUDED and the answer is `cache` -- confirmed by `magisk --preinit-device`.
# native/src/init/mount.cpp :: mount_preinit_dir() then does
#   xmknod(PREINITDEV, S_IFBLK|0600, dev)
#
# SAFETY: /cache is one of the two partitions we are allowed to touch (the other
# is /data).  Creating a device NODE inside our own tmpfs writes no partition at
# all.  magiskd will use the existing rw mount of that device and only create a
# small directory inside /cache.
MT=/debug_ramdisk
AT="$MT/.magisk"
DEV="$AT/device/preinit"
CACHE=/dev/block/by-name/cache

echo "[env] enforce=$(getenforce) uid=$(id -u) attr=$(cat /proc/self/attr/current 2>/dev/null)"
echo "[preinit] target partition: $(magisk --preinit-device 2>&1)"

ls -la "$CACHE" 2>&1
# The major:minor must be the one mountinfo reports for the MOUNT of that
# partition -- that is literally what setup_preinit_dir() compares:
#     if info.root == "/" && info.device == preinit_dev && rw
# `stat` on the by-name SYMLINK yields st_rdev 0:0 (a bogus node), so read it
# from /proc/self/mountinfo field 3 instead.
MM=$(awk '$5=="/cache"{print $3; exit}' /proc/self/mountinfo 2>/dev/null)
MAJ=${MM%%:*}; MIN=${MM##*:}
if [ -z "$MM" ] || [ -z "$MAJ" ] || [ -z "$MIN" ]; then
  # fall back to the resolved device node
  MM=$(stat -L -c '%t %T' "$(readlink -f "$CACHE" 2>/dev/null)" 2>/dev/null)
  MAJ=$((16#${MM%% *})); MIN=$((16#${MM##* }))
fi
echo "[preinit] $CACHE mountinfo major:minor = $MAJ:$MIN"

rm -f "$DEV" 2>/dev/null
mknod "$DEV" b "$MAJ" "$MIN" 2>&1; echo "[preinit] mknod rc=$?"
chmod 600 "$DEV" 2>/dev/null
chcon u:object_r:magisk_file:s0 "$DEV" 2>/dev/null
ls -la "$DEV" 2>&1

# the block device must survive a daemon restart, so also record it for the
# enable script; now restart magiskd so setup_preinit_dir() runs.
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$AT/device/socket" "$AT/device/log" 2>/dev/null
# re-lay the one-shot stub.apk before every daemon start
cp -f /data/adb/magisk/stub.apk "$MT/stub.apk" 2>/dev/null
chmod 644 "$MT/stub.apk" 2>/dev/null
chcon u:object_r:magisk_file:s0 "$MT/stub.apk" 2>/dev/null
MAGISKTMP=$MT magisk --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('bootloop',0);" 2>/dev/null
MAGISKTMP=$MT magisk --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('zygisk',1);" 2>/dev/null
o=$(MAGISKTMP="$MT" timeout 90 runcon u:r:magisk:s0 "$MT/magisk" --post-fs-data 2>&1); echo "[stage --post-fs-data] rc=$? out=[$o]"
sleep 3
MAGISKTMP="$MT" "$MT/magisk" --service >/dev/null 2>&1
MAGISKTMP="$MT" "$MT/magisk" --boot-complete >/dev/null 2>&1

echo "[daemon] $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr '\n' '|')"
echo "[preinit] after post-fs-data: $(ls -la "$DEV" 2>&1)"
echo "[preinit] mirror: $(ls -la "$AT/preinit" 2>&1)"
echo "[log] $(grep -iE "preinit" /cache/magisk.log 2>/dev/null | tail -4 | tr '\n' '|')"

echo "== env_check verdict =="
MAGISKBIN=/data/adb/magisk MAGISKTMP=$MT . /data/adb/magisk/app_functions.sh
env_check 30.7 30700; echo "env_check_rc=$?  (0 = the app is satisfied)"
