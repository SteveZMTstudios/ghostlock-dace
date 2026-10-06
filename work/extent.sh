#!/system/bin/sh
echo "=== DRY RUN restorecon: which files have a WRONG label? ==="
for d in /data/misc /data/system /data/data /data/user_de/0 /data/user/0 /data/local/tmp /data/app /data/adb; do
  echo "----- $d"
  restorecon -R -n "$d" 2>&1 | grep -v '^SELinux: Loaded' | head -12
done
echo "=== and the doors themselves ==="
ls -laZ /data/local/tmp/su /data/local/tmp/glroot.sock /data/local/tmp/glroot.info 2>&1
echo "=== Bluetooth: enable and watch ==="
svc bluetooth enable 2>&1 | head -1
sleep 10
echo "bt_pid=$(pidof com.android.bluetooth | wc -w)"
echo "aborts=$(logcat -d -b crash | grep -ac 'Abort message')"
logcat -d -b all | grep -aE 'WriteToFile|FromPath\(config_file_path' | tail -2
dumpsys bluetooth_manager 2>/dev/null | grep -m4 -E 'enabled|state' | head -4
