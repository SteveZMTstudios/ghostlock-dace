#!/system/bin/sh
# magisk-probe.sh -- inspect magiskd's own state.  Run as root (via the payload's
# root channel).  Read-only: it selects, it does not write.
export MAGISKTMP=/debug_ramdisk/.magisk
M="$MAGISKTMP/magisk"

echo "=== magiskd ==="
ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magisk
echo "=== /data/adb ==="
ls -la /data/adb/ 2>&1
echo "=== magisk.db schema ==="
"$M" --sqlite "SELECT type,name,sql FROM sqlite_master;" 2>&1
echo "=== settings ==="
"$M" --sqlite "SELECT * FROM settings;" 2>&1
echo "=== policies ==="
"$M" --sqlite "SELECT * FROM policies;" 2>&1
echo "=== magisk -v ==="
"$M" -v 2>&1
echo "=== tmpfs tree ==="
find /debug_ramdisk/.magisk -maxdepth 3 2>/dev/null | head -30
echo "=== log tail ==="
tail -20 /cache/magisk.log 2>&1
