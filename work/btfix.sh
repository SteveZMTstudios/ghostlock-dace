#!/system/bin/sh
echo "=== /data/misc/bluedroid BEFORE ==="
ls -ldZ /data/misc/bluedroid 2>&1
ls -laZ /data/misc/bluedroid 2>&1 | head -8
BAK=/data/local/tmp/bt_config.conf.bak
cp -f /data/misc/bluedroid/bt_config.conf "$BAK" 2>/dev/null && echo "backup: $BAK ($(wc -c <"$BAK") bytes)"
echo "=== 1) restore SELinux labels ==="
restorecon -R -v /data/misc/bluedroid 2>&1 | head -8
echo "=== 2) make ownership match the directory (sticky-dir rename rule) ==="
OWN=$(stat -c '%u:%g' /data/misc/bluedroid)
echo "dir owner=$OWN"
for f in /data/misc/bluedroid/bt_config.conf /data/misc/bluedroid/bt_config.conf.new; do
  [ -e "$f" ] && { chown "$OWN" "$f" 2>&1 | head -1; chmod 660 "$f" 2>&1 | head -1; }
done
rm -f /data/misc/bluedroid/bt_config.conf.new
echo "=== AFTER ==="
ls -laZ /data/misc/bluedroid 2>&1 | head -8
echo "=== 3) enable BT and see if it survives ==="
cmd bluetooth_manager enable 2>&1 | head -1
sleep 8
echo "bt_pid=$(pidof com.android.bluetooth | wc -w)"
echo "aborts_total=$(logcat -d -b crash 2>/dev/null | grep -ac 'Abort message')"
echo "=== 4) can the stack write its config now? ==="
logcat -d -b all 2>/dev/null | grep -aE "WriteToFile|FromPath\(config_file_path" | tail -3
