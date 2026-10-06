#!/system/bin/sh
echo "=== am i root? ==="; id
echo "=== bluedroid: what does the LABEL look like? ==="
ls -ldZ /data/misc/bluedroid
ls -laZ /data/misc/bluedroid/
echo "=== same damage elsewhere? /data/local/tmp entries shell could not even stat ==="
ls -laZ /data/local/tmp/ | grep -E ' su$|glroot|fix\.log|ho2\.sh|ho3\.sh|roottest|sutest|rl[0-9]+\.log' | head -12
echo "=== DRY RUN: every file under /data whose label is wrong (top 40) ==="
restorecon -R -n /data 2>&1 | head -40
echo "=== fix the bluetooth tree ==="
restorecon -R -v /data/misc/bluedroid 2>&1 | head -10
ls -laZ /data/misc/bluedroid/
echo "=== enable BT and watch ==="
cmd bluetooth_manager enable
sleep 8
echo "bt_pid=$(pidof com.android.bluetooth | wc -w)"
echo "aborts=$(logcat -d -b crash | grep -ac 'Abort message')"
logcat -d -b all | grep -aE 'WriteToFile|FromPath\(config_file_path' | tail -2
