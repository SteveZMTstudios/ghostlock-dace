#!/system/bin/sh
# magisk-root-access.sh -- the su gate is NOT about BFU and NOT about the policy
# table.  Measured 2026-10-05 21:02 under AFU (ce_available=true,
# RUNNING_UNLOCKED): `magisk su` from uid 2000 is still "Permission denied", and
# magiskd logs a bare "su: request rejected (2000)" with NO pkg/signature line --
# i.e. the daemon never even tried to consult the manager app.  A bare rejection
# with a policy row of ALLOW in place points at Magisk's OWN root-access switch,
# which is a separate DB setting and defaults to something that excludes adb.
export MAGISKTMP=/debug_ramdisk/.magisk
MT="$MAGISKTMP"; M="$MT/magisk"

echo "=== settings BEFORE ==="
"$M" --sqlite "SELECT * FROM settings;" 2>&1
echo "=== policies BEFORE ==="
"$M" --sqlite "SELECT * FROM policies;" 2>&1

echo "=== set root_access=3 (apps+adb), zygisk=1, and keep the allow row ==="
"$M" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('root_access','3');" 2>&1
"$M" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('zygisk','1');" 2>&1
"$M" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (2000,1,2147483647,1,1);" 2>&1
"$M" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (0,1,2147483647,1,1);" 2>&1

echo "=== restart magiskd so the settings are re-read ==="
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$MT/device/socket" "$MT/device/log"
MAGISKTMP="$MT" runcon u:r:magisk:s0 "$MT/magisk" --daemon
sleep 3
ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magisk
echo "magisk -v -> $("$M" -v 2>&1)"
echo "=== settings AFTER ==="
"$M" --sqlite "SELECT * FROM settings;" 2>&1
echo "=== policies AFTER ==="
"$M" --sqlite "SELECT * FROM policies;" 2>&1
echo "=== su as root caller (control) ==="
o=$(MAGISKTMP="$MT" timeout 10 "$M" su -c 'id' 2>&1); echo "rc=$? out=[$o]"
echo "=== log ==="
tail -10 /cache/magisk.log 2>&1
