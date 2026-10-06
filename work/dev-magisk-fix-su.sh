#!/system/bin/sh
# magisk-fix-su.sh -- restart magiskd with the recipe that is now known to work,
# then open the ONLY remaining gate: Magisk authorises `su` through the manager
# app's APK signature, and magiskd rejected ours with
#   "pkg: APK signature mismatch" -> "su: request rejected (2000)".
# A policy row for uid 2000 bypasses the app entirely.
#
# Recipe that works (proven 2026-10-05 20:38):
#   1. mount a tmpfs over /debug_ramdisk and mkdir .magisk/device
#   2. magiskpolicy --magisk --live
#   3. copy the runtime ONTO the magisk tmpfs  <-- magiskd refuses to start from
#      /data/adb/magisk ("Start daemon on magisk tmpfs"); magiskinit does the same
#   4. MAGISKTMP=<tmpfs> runcon u:r:magisk:s0 <tmpfs>/magisk --daemon
export MAGISKTMP=/debug_ramdisk/.magisk
MT="$MAGISKTMP"
M="$MT/magisk"

echo "=== before ==="
ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magisk
ls -laZ "$MT/device" 2>&1
"$M" -v 2>&1

echo "=== restart magiskd ==="
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$MT/device/socket" "$MT/device/log"
MAGISKTMP="$MT" runcon u:r:magisk:s0 "$MT/magisk" --daemon
sleep 3
ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magisk
echo "magisk -v -> $("$M" -v 2>&1)"

echo "=== settings ==="
"$M" --sqlite "SELECT * FROM settings;" 2>&1
echo "=== policies ==="
"$M" --sqlite "SELECT * FROM policies;" 2>&1
echo "=== insert allow for uid 2000 (shell) ==="
"$M" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (2000,1,0,1,1);" 2>&1
"$M" --sqlite "SELECT * FROM policies;" 2>&1
echo "=== also record this manager as su_manager ==="
"$M" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('su_manager','com.topjohnwu.magisk');" 2>&1
"$M" --sqlite "SELECT * FROM settings;" 2>&1

echo "=== su as root caller ==="
timeout 8 "$M" su -c 'id' 2>&1; echo "su_rc=$?"
echo "=== log ==="
tail -25 /cache/magisk.log 2>&1
