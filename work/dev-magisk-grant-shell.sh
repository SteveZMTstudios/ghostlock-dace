#!/system/bin/sh
# magisk-grant-shell.sh -- open the su gate for uid 2000 and restart magiskd so
# it re-reads the policy database.
#
# Why: magiskd authorises `su` by consulting /data/adb/magisk.db.  Our first
# attempt inserted the row AFTER magiskd had started (20:40:27 start, insert
# 20:40:3x) and the requests at 20:40:43/45 were still rejected -- consistent
# with magiskd caching the DB.  Also write `until` as a far-future epoch so the
# row is valid under either reading of "0" (never expires vs already expired).
export MAGISKTMP=/debug_ramdisk/.magisk
MT="$MAGISKTMP"; M="$MT/magisk"

echo "=== policies before ==="
"$M" --sqlite "SELECT * FROM policies;" 2>&1

echo "=== grant uid 2000 (shell) + 0 (root), far-future until ==="
"$M" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (2000,1,2147483647,1,1);" 2>&1
"$M" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (0,1,2147483647,1,1);" 2>&1

echo "=== restart magiskd so the policy is re-read ==="
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$MT/device/socket" "$MT/device/log"
MAGISKTMP="$MT" runcon u:r:magisk:s0 "$MT/magisk" --daemon
sleep 3
ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magisk
echo "magisk -v -> $("$M" -v 2>&1)"
echo "=== policies after ==="
"$M" --sqlite "SELECT * FROM policies;" 2>&1
echo "=== who is the recorded manager (may be the reason for the signature check) ==="
"$M" --sqlite "SELECT * FROM settings;" 2>&1
echo "=== log ==="
tail -12 /cache/magisk.log 2>&1
