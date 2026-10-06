#!/system/bin/sh
# magiskd-up.sh -- phase 2.  Runs on a window the hunt has ALREADY WON.
#
# ROOT CAUSE, 2026-10-05 21:40, from the Magisk source (topjohnwu/Magisk,
# native/src/core/package.rs) rather than from guessing:
#
#   preserve_stub_apk():  trusted_cert = read_certificate(<MAGISKTMP>/stub.apk)
#   check_orig():         if cert.is_empty() || cert != trusted_cert:
#                             error!("pkg: APK signature mismatch: ...")
#                             uninstall_pkg(APP_PACKAGE_NAME)      <-- by design
#
# The trusted certificate is NOT hardcoded and NOT in the database: Magisk reads
# it at runtime out of `stub.apk`, which magiskinit drops into MAGISKTMP at boot,
# and then deletes the file.  Ours is never there, so Magisk logs
#   remove '/debug_ramdisk/stub.apk': No such file or directory
# leaves trusted_cert EMPTY, and then correctly treats the OFFICIAL manager as a
# fake and uninstalls it.  That single defect produced BOTH symptoms:
#   * the app "disappearing by itself" (logcat: `pm_uninstall: com.topjohnwu.magisk`)
#   * the su gate (`su: request rejected`) -- there is no trusted manager to
#     authorise the request against.
#
# The other half is layout: magiskinit mounts its tmpfs AT /debug_ramdisk and puts
# magisk32 / magiskpolicy / busybox / magiskinit / stub.apk directly under it
# (with .magisk/ holding the socket).  We had put the runtime under
# /debug_ramdisk/.magisk/, which is why the daemon also logged
#   bind_mount '/debug_ramdisk/magisk' ... : No such file or directory
#
# So this script lays the runtime down where MAGISKTMP says it should be, with
# stub.apk present, and then judges the result by the ONE thing that matters:
# whether magiskd calls pm_uninstall again.
MT=/debug_ramdisk
MB=/data/adb/magisk
LOG=/data/local/tmp/magiskd-up.log
exec >>"$LOG" 2>&1
echo "===================== magiskd-up $(date) ====================="

echo "=== state ==="
echo "ce_available=$(getprop sys.user.0.ce_available) enforce=$(getenforce) checkreqprot=$(cat /sys/fs/selinux/checkreqprot)"
APK=$(pm path com.topjohnwu.magisk 2>/dev/null | sed 's/^package://' | tr -d '\r')
echo "pm path -> [$APK]"
[ -n "$APK" ] && echo "sha256  -> $(toybox sha256sum "$APK" 2>&1 | cut -d' ' -f1)"

echo "=== lay the runtime down the way magiskinit does ==="
echo "pre: $(ls "$MT" 2>&1 | tr '\n' ' ')"
mkdir -p "$MT/.magisk/device" 2>/dev/null
for f in magisk magisk32 magiskpolicy magiskinit busybox init-ld stub.apk util_functions.sh; do
  if [ -f "$MB/$f" ]; then
    cp -f "$MB/$f" "$MT/$f" 2>/dev/null
    echo "  placed $f ($(stat -c %s "$MT/$f" 2>/dev/null) bytes)"
  else
    echo "  MISSING in $MB: $f"
  fi
done
chmod 755 "$MT"/magisk "$MT"/magisk32 "$MT"/magiskpolicy "$MT"/magiskinit "$MT"/busybox 2>/dev/null
chmod 644 "$MT"/stub.apk 2>/dev/null
for f in "$MT"/*; do chcon u:object_r:magisk_file:s0 "$f" 2>/dev/null; done
echo "post: $(ls "$MT" 2>&1 | tr '\n' ' ')"

echo "=== start magiskd with MAGISKTMP=$MT ==="
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$MT/.magisk/device/socket" "$MT/.magisk/device/log" 2>/dev/null
logcat -b all -c 2>/dev/null
MAGISKTMP="$MT" runcon u:r:magisk:s0 "$MT/magisk" --daemon
sleep 4
ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magisk
echo "magisk -v -> $(MAGISKTMP=$MT "$MT/magisk" -v 2>&1)"

echo "=== VERDICT from magiskd's own log ==="
logcat -b all -d -v time 2>/dev/null | grep -E "Magisk|PackageManager" | grep -iE "signature|uninstall|manager|stub|mismatch|Magisk " | tail -20
echo "--- did it uninstall again? ---"
if logcat -b all -d 2>/dev/null | grep -q "pm_uninstall"; then
  echo "STILL UNINSTALLING -- the stub/layout fix did not take"
else
  echo "no pm_uninstall in this window"
fi
echo "manager after: [$(pm path com.topjohnwu.magisk 2>/dev/null | tr -d '\r')]"

echo "=== settings / policies ==="
MAGISKTMP="$MT" "$MT/magisk" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('root_access','3');" 2>&1
MAGISKTMP="$MT" "$MT/magisk" --sqlite "SELECT * FROM settings;" 2>&1
MAGISKTMP="$MT" "$MT/magisk" --sqlite "SELECT * FROM policies;" 2>&1

echo "=== boot stages ==="
for st in --post-fs-data --service --boot-complete; do
  o=$(MAGISKTMP="$MT" "$MT/magisk" "$st" 2>&1); echo "[$st] rc=$? out=[$o]"
done

echo "=== su as root caller (control) ==="
o=$(MAGISKTMP="$MT" timeout 12 "$MT/magisk" su -c 'id' 2>&1); echo "rc=$? out=[$o]"
echo "===================== magiskd-up done ====================="
