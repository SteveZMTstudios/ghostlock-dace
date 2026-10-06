#!/system/bin/sh
# dev-daemon-up.sh -- lay the Magisk boot-chain artifacts on MAGISKTMP and start
# magiskd from the tmpfs in the magisk domain.
#
# RE-RUN AFTER EVERY DAEMON RESTART.  magiskd's preserve_stub_apk() READS THEN
# DELETES $MAGISKTMP/stub.apk -- that file is a per-boot artifact, which is
# exactly why magiskinit re-creates it on every boot.  If it is missing when the
# daemon starts, trusted_cert stays empty, check_orig() declares the OFFICIAL
# manager "APK signature mismatch", and every su request is refused (and the
# manager gets uninstalled).
#
# Layout is taken from topjohnwu/Magisk:
#   native/src/init/rootdir.cpp  patch_ro_root(): tmp_dir = /debug_ramdisk,
#                                extract_files() -> magisk, stub.apk, init-ld
#   native/src/include/consts.rs INTERNAL_DIR ".magisk" ->
#                                $MAGISKTMP/.magisk/{config,worker,busybox,device,rootdir}
#   native/src/init/rootdir.rs   inject_magisk_rc(): the daemon is started by
#                                `exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --post-fs-data`
MT=/debug_ramdisk
SRC=/data/adb/magisk
echo "[env] enforce=$(getenforce) uid=$(id -u) attr=$(cat /proc/self/attr/current 2>/dev/null)"

# ---- 1. tmpfs ----
grep -q " $MT " /proc/mounts || { mount -t tmpfs -o mode=755 tmpfs "$MT" 2>&1; echo "[tmpfs] mount rc=$?"; }
chmod 755 "$MT" 2>/dev/null

# ---- 2. .magisk/ scaffolding (consts.rs INTERNAL_DIR family) ----
# A stray FILE named .magisk/busybox (left by the pre-fix layout) shadows the
# directory magiskd wants -> "open '.../.magisk/busybox/busybox': Not a directory".
[ -f "$MT/.magisk/busybox" ] && { rm -f "$MT/.magisk/busybox"; echo "[layout] removed stray .magisk/busybox file"; }
mkdir -p "$MT/.magisk/device" "$MT/.magisk/busybox" "$MT/.magisk/worker" "$MT/.magisk/rootdir"

# ---- 3. the runtime on the tmpfs ROOT (extract_files) ----
for f in magisk stub.apk init-ld magiskpolicy busybox util_functions.sh magiskinit; do
  [ -f "$SRC/$f" ] && { cp -f "$SRC/$f" "$MT/$f" 2>/dev/null; echo "[lay] $f rc=$?"; }
done
chmod 755 "$MT"/magisk "$MT"/magiskpolicy "$MT"/busybox "$MT"/magiskinit "$MT"/init-ld 2>/dev/null
chmod 644 "$MT"/stub.apk "$MT"/util_functions.sh 2>/dev/null
cp -f "$SRC/busybox" "$MT/.magisk/busybox/busybox" 2>/dev/null
for f in "$MT"/*; do chcon u:object_r:magisk_file:s0 "$f" 2>/dev/null; done
chcon u:object_r:magisk_file:s0 "$MT/.magisk/busybox/busybox" 2>/dev/null
chmod 600 /data/adb/magisk.db 2>/dev/null

echo "[lay] tmpfs root: $(ls "$MT" 2>&1 | tr '\n' ' ')"
echo "[lay] stub.apk present (will be CONSUMED by the daemon): $([ -f "$MT/stub.apk" ] && echo YES || echo NO)"

# ---- 4. restart magiskd ----
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$MT/.magisk/device/socket" "$MT/.magisk/device/log" 2>/dev/null
echo "--- MARKER daemon-up $(date +%H:%M:%S) ---" >>/cache/magisk.log 2>&1
setsid /system/bin/sh -c "MAGISKTMP=$MT runcon u:r:magisk:s0 $MT/magisk --daemon; echo RC=\$? >>/data/local/tmp/daemon-up.rc" </dev/null >/dev/null 2>&1
sleep 4

echo "[magiskd] $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr '\n' '|')"
echo "[magiskd] rc=$(cat /data/local/tmp/daemon-up.rc 2>/dev/null)"
echo "[magiskd] -v=$(MAGISKTMP=$MT "$SRC/magisk" -v 2>&1)"
echo "[magiskd] socket/log: $(ls -la "$MT/.magisk/device" 2>&1 | tail -2 | tr '\n' '|')"
echo "[stub] after start: $([ -f "$MT/stub.apk" ] && echo STILL_THERE_UNEXPECTED || echo CONSUMED_AS_EXPECTED)"
echo "[logtail] $(tail -4 /cache/magisk.log 2>&1 | tr '\n' '|')"
echo "[done]"
