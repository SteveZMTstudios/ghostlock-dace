#!/system/bin/sh
# dev-su-probe3.sh -- run the daemon's exact query and inspect the DB.
MT=/debug_ramdisk
M=/data/adb/magisk/magisk
q() { MAGISKTMP=$MT "$M" --sqlite "$1" 2>&1; }
echo "== the daemon's exact query, uid=2000 =="
q "SELECT policy,logging,notification FROM policies WHERE uid=2000 AND (until=0 OR until>strftime('%s','now'));"
echo "== the daemon's exact query, uid=0 =="
q "SELECT policy,logging,notification FROM policies WHERE uid=0 AND (until=0 OR until>strftime('%s','now'));"
echo "== what strftime returns =="
q "SELECT strftime('%s','now');"
echo "== schema =="
q ".schema policies"
q ".schema settings"
echo "== all policies rows =="
q "SELECT uid,policy,until,logging,notification FROM policies;"
echo "== all settings rows =="
q "SELECT key,value FROM settings;"
echo "== db files =="
ls -la /data/adb/magisk.db* /data/adb/magisk/magisk.db 2>&1
echo "== sdk =="
getprop ro.build.version.sdk
echo "== does the manager resolve? =="
q "SELECT key,value FROM settings WHERE key='su_manager';"
ls -la /data/app/*/com.topjohnwu.magisk*/base.apk 2>&1 | head -3
echo "== done =="
