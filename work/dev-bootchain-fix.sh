#!/system/bin/sh
# dev-bootchain-fix.sh -- plant exactly what a Magisk-patched boot chain plants,
# at runtime, then start magiskd the way magiskinit would.
#
# WHY: our earlier windows laid the runtime down under /debug_ramdisk/.magisk/.
# A real magiskinit does NOT do that -- see topjohnwu/Magisk:
#   native/src/init/rootdir.cpp :: patch_ro_root()
#     tmp_dir = "/debug_ramdisk"            (MAGISKTMP; "/sbin" only on old devices)
#     setup_tmp(tmp_dir); chdir(tmp_dir);
#     extract_files(false)                  -> magisk, stub.apk, init-ld  (tmpfs ROOT)
#     handle_sepolicy()                     -> magisk rules in the LIVE policy
#     patch_rc_scripts(...)                 -> inject_magisk_rc() into init.rc
#   native/src/init/rootdir.rs :: inject_magisk_rc()   -> the `magisk` service
#   assets/boot_patch.sh (in the APK)      -> what goes into the BOOT ramdisk:
#     init        <- magiskinit
#     overlay.d/sbin/magisk.xz, stub.xz, init-ld.xz
#     .backup/.magisk  (KEEPVERITY/KEEPFORCEENCRYPT/RECOVERYMODE/VENDORBOOT/PREINITDEVICE/SHA1)
#
# The piece we were missing is stub.apk: magiskd reads its trusted certificate out
# of $MAGISKTMP/stub.apk (preserve_stub_apk) and uninstalls the manager BY DESIGN
# when it cannot (check_orig -> "pkg: APK signature mismatch" -> pm_uninstall).
#
# Runs as root inside the permissive window.  Idempotent and read-mostly.
LOG=/data/local/tmp/bootchain.log
exec >>"$LOG" 2>&1
echo "===================== bootchain $(date) ====================="

MT=/debug_ramdisk          # MAGISKTMP -- the tmpfs ROOT, not $MT/.magisk
SRC=/data/adb/magisk       # where magisk_from_app.sh assembled the runtime
echo "[env] uid=$(id -u) attr=$(cat /proc/self/attr/current 2>/dev/null) enforce=$(getenforce)"
echo "[env] ce=$(getprop sys.user.0.ce_available) user=$(dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1)"

# ---------------------------------------------------- 1. the tmpfs (magiskinit puts it here)
if ! grep -q " $MT " /proc/mounts; then
  mount -t tmpfs -o mode=755 tmpfs "$MT" 2>&1; echo "[tmpfs] mount rc=$?"
fi
chmod 755 "$MT" 2>/dev/null
mkdir -p "$MT/.magisk/device" 2>&1; echo "[tmpfs] .magisk/device rc=$?"
echo "[tmpfs] $(grep " $MT " /proc/mounts | head -1)"

# ------------------------- 2. the runtime on the tmpfs ROOT (rootdir.cpp extract_files)
# Faithful set: magisk, stub.apk, init-ld.  We also carry the userspace tools that a
# real overlay.d/sbin supplies, because Magisk's own scripts expect them via MAGISKTMP.
for f in magisk stub.apk init-ld magiskpolicy magisk32 busybox util_functions.sh magiskinit; do
  if [ -f "$SRC/$f" ]; then
    cp -f "$SRC/$f" "$MT/$f" 2>/dev/null; echo "[lay] $f ($(stat -c%s "$SRC/$f" 2>/dev/null) B) rc=$?"
  else
    echo "[lay] $f -- not in $SRC"
  fi
done
chmod 755 "$MT"/magisk "$MT"/magisk32 "$MT"/magiskpolicy "$MT"/magiskinit "$MT"/busybox "$MT"/init-ld 2>/dev/null
chmod 644 "$MT"/stub.apk "$MT"/util_functions.sh 2>/dev/null
for f in "$MT"/*; do chcon u:object_r:magisk_file:s0 "$f" 2>/dev/null; done
echo "[lay] tmpfs root: $(ls "$MT" 2>&1 | tr '\n' ' ')"
echo "[lay] CRITICAL stub.apk: $([ -f "$MT/stub.apk" ] && echo YES || echo NO)  (missing => magiskd uninstalls the manager by design)"

# ------------------------------------- 3. /data/adb layout (magiskinit ensures it exists)
mkdir -p /data/adb/modules /data/adb/post-fs-data.d /data/adb/service.d 2>/dev/null
echo "[dataadb] $(ls /data/adb 2>&1 | tr '\n' ' ')"
echo "[dataadb] magiskruntime: $(ls /data/adb/magisk 2>&1 | wc -l) entries; stub.apk=$([ -f /data/adb/magisk/stub.apk ] && echo YES || echo NO)"

# ------------------------------ 4. restart magiskd, from the tmpfs, in the magisk domain
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$MT/.magisk/device/socket" "$MT/.magisk/device/log" 2>/dev/null
logcat -b all -c 2>/dev/null
setsid /system/bin/sh -c "MAGISKTMP=$MT runcon u:r:magisk:s0 $MT/magisk --daemon; echo RC=\$? >>/data/local/tmp/bootchain.daemon.rc" </dev/null >/dev/null 2>&1
sleep 4
echo "[magiskd] $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr '\n' '|')"
echo "[magiskd] rc=$(cat /data/local/tmp/bootchain.daemon.rc 2>/dev/null)"
echo "[magiskd] -v=$(MAGISKTMP=$MT "$SRC/magisk" -v 2>&1)"
echo "[magiskd] socket/log: $(ls -laZ "$MT/.magisk/device" 2>&1 | tail -3 | tr '\n' '|')"
echo "[magiskd] /cache/magisk.log: $(tail -3 /cache/magisk.log 2>&1 | tr '\n' '|')"

# ------------------------------------------------ 5. THE VERDICT: does it still uninstall?
unins=$(logcat -b all -d 2>/dev/null | grep -c pm_uninstall)
mism=$(logcat -b all -d 2>/dev/null | grep -c "signature mismatch")
echo "[verdict] pm_uninstall=$unins  signature_mismatch=$mism"
if [ "$unins" = "0" ] && [ "$mism" = "0" ]; then
  echo "[verdict] MANAGER SURVIVED -- stub.apk fix took"
else
  echo "[verdict] STILL BROKEN -- magiskd is still rejecting the manager"
fi
logcat -b all -d 2>/dev/null | grep -iE "Magisk|PackageManager" | grep -iE "signature|uninstall|stub|mismatch|denied" | tail -10

# ------------------------------------------------ 6. boot stages, in the order init uses
for st in --post-fs-data --service --boot-complete; do
  o=$(MAGISKTMP="$MT" "$SRC/magisk" "$st" 2>&1); echo "[stage $st] rc=$? out=[$(echo "$o" | tail -2 | tr '\n' '|')]"
done

# ------------------------------------------------ 7. su, root caller (uid 2000 tested from host)
o=$(MAGISKTMP="$MT" timeout 10 "$SRC/magisk" su -c 'id' 2>&1); echo "[su root-caller] rc=$? out=[$o]"
echo "[after] manager: $(pm path com.topjohnwu.magisk 2>&1)"
echo "===================== bootchain done ====================="
