#!/system/bin/sh
# dev-su-probe.sh -- why is su for uid 2000 still refused, now that the manager
# is present AND $MAGISKTMP/stub.apk exists?  Run through the root channel.
MT=/debug_ramdisk
M=/data/adb/magisk/magisk
echo "== env =="
echo "enforce=$(getenforce) checkreqprot=$(cat /sys/fs/selinux/checkreqprot 2>/dev/null)"
echo "ce=$(getprop sys.user.0.ce_available) user=$(dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1)"
echo "== magiskd =="
ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd
echo "== socket =="
ls -laZ "$MT/.magisk/device" 2>&1
echo "== /cache/magisk.log (tail) =="
tail -30 /cache/magisk.log 2>&1
echo "== magisk.db: policies =="
MAGISKTMP=$MT "$M" --sqlite "SELECT * FROM policies;" 2>&1
echo "== magisk.db: settings =="
MAGISKTMP=$MT "$M" --sqlite "SELECT * FROM settings;" 2>&1
echo "== magisk.db: denylist/root_access probe =="
MAGISKTMP=$MT "$M" --sqlite "SELECT key,value FROM settings WHERE key LIKE '%root%' OR key LIKE '%su%';" 2>&1
echo "== the version of the binary the client uses =="
MAGISKTMP=$MT "$MT/magisk" -v 2>&1
echo "== su as uid 2000, with strace-ish diagnostics =="
su_path="$MT/magisk"
echo "(client via adb shell is tested from the host)"
echo "== done =="
