#!/system/bin/sh
# dev-test-postfsdata.sh -- the init.rc starts magiskd with `--post-fs-data`, not
# `--daemon`.  preserve_stub_apk() is never reached on the --daemon path, so
# trusted_cert stays empty and check_orig() calls the OFFICIAL manager a
# signature mismatch.  Test the real entry point.
MT=/debug_ramdisk
M=/data/adb/magisk/magisk
SRC=/data/adb/magisk

echo "== stop the daemon =="
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$MT/.magisk/device/socket" "$MT/.magisk/device/log" 2>/dev/null

echo "== re-lay stub.apk (consumed by every preserve_stub_apk call) =="
cp -f "$SRC/stub.apk" "$MT/stub.apk" 2>/dev/null
chmod 644 "$MT/stub.apk" 2>/dev/null
chcon u:object_r:magisk_file:s0 "$MT/stub.apk" 2>/dev/null
ls -la "$MT/stub.apk" 2>&1

echo "== start via --post-fs-data under the magisk domain (what init.rc does) =="
o=$(MAGISKTMP="$MT" timeout 60 runcon u:r:magisk:s0 "$MT/magisk" --post-fs-data 2>&1); echo "rc=$? out=[$o]"
sleep 2
echo "[magiskd] $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr '\n' '|')"
echo "[stub] now: $([ -f "$MT/stub.apk" ] && echo STILL_THERE || echo CONSUMED -- so preserve_stub_apk RAN)"
echo "[logtail] $(tail -5 /cache/magisk.log 2>&1 | tr '\n' '|')"
echo "== done =="
