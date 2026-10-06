#!/system/bin/sh
# dev-su-fix1.sh -- is the daemon reading the same /data/adb/magisk.db we are?
# Rewrite the policy with until=0 (the SQL treats 0 as "never expire"), restart
# the daemon, and record the daemon's own view of the filesystem.
MT=/debug_ramdisk
M=/data/adb/magisk/magisk
D=$(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}' | head -1)
echo "daemon pid=$D"

echo "== the db file, as we (u:r:kernel:s0) see it =="
ls -la /data/adb/ 2>&1 | head -12
ls -la /data/adb/magisk.db 2>&1

echo "== the daemon's view of /data/adb =="
ls -la "/proc/$D/root/data/adb" 2>&1 | head -12
ls -la "/proc/$D/cwd" 2>&1
echo "-- daemon mountinfo (data) --"
grep -E " /data( |$)| /data/adb" "/proc/$D/mountinfo" 2>&1 | head -6
echo "-- our mountinfo (data) --"
grep -E " /data( |$)| /data/adb" /proc/self/mountinfo 2>&1 | head -6

echo "== db errors in the daemon log =="
grep -iE "sqlite|magisk\.db|database" /cache/magisk.log 2>&1 | tail -8

echo "== rewrite the policy (until=0 == never) =="
MAGISKTMP=$MT "$M" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (2000,1,0,1,1);" 2>&1
MAGISKTMP=$MT "$M" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('root_access',3);" 2>&1
MAGISKTMP=$MT "$M" --sqlite "SELECT uid,policy,until FROM policies;" 2>&1
MAGISKTMP=$MT "$M" --sqlite "SELECT key,value FROM settings;" 2>&1
sync

echo "== restart the daemon =="
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$MT/.magisk/device/socket" "$MT/.magisk/device/log" 2>&1
echo "--- MARKER restart $(date +%H:%M:%S) ---" >>/cache/magisk.log 2>&1
setsid /system/bin/sh -c "MAGISKTMP=$MT runcon u:r:magisk:s0 $MT/magisk --daemon; echo RC=\$? >>/data/local/tmp/su-fix1.rc" </dev/null >/dev/null 2>&1
sleep 4
echo "[magiskd] $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr '\n' '|')"
echo "[magiskd] rc=$(cat /data/local/tmp/su-fix1.rc 2>/dev/null)"
echo "== log tail =="
tail -6 /cache/magisk.log 2>&1
echo "== done (host will test su) =="
