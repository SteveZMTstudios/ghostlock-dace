#!/system/bin/sh
# Look at what magiskd stores about the manager app: if it keeps an expected
# signature, the "APK signature mismatch" comes from a stale/absent entry and can
# be repaired; if it derives it from stub.apk, the installed manager is signed
# with a different key than the stub it was extracted from.
export MAGISKTMP=/debug_ramdisk/.magisk
M="$MAGISKTMP/magisk"
echo "=== sqlite_master ==="
"$M" --sqlite "SELECT name, sql FROM sqlite_master;" 2>&1
echo "=== settings (all) ==="
"$M" --sqlite "SELECT * FROM settings;" 2>&1
echo "=== policies (all) ==="
"$M" --sqlite "SELECT * FROM policies;" 2>&1
echo "=== manager apk on disk ==="
ls -la /data/app/*/com.topjohnwu.magisk*/base.apk 2>&1
ls -la /data/app/*/com.topjohnwu.magisk* 2>&1 | head -20
echo "=== is the app still installed per pm ==="
pm list packages 2>&1 | grep -i magisk
echo "=== stub.apk identity ==="
ls -la /data/adb/magisk/stub.apk 2>&1
echo "=== last 20 log lines ==="
tail -20 /cache/magisk.log 2>&1
