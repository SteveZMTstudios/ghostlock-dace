#!/system/bin/sh
# check-manager-apk.sh -- is the package RECORD there but the APK FILE gone?
# `pm path` returns the path the package database believes in; it does not prove
# the file exists.  On this watch those two have diverged (magiskd: "pkg: APK
# signature mismatch", operator: "Magisk app fails to start"), which is the
# signature of a package whose install never became durable -- not a signature
# problem at all.
P=com.topjohnwu.magisk
APK=$(pm path "$P" 2>/dev/null | sed 's/^package://' | tr -d '\r')
echo "pm path      : [${APK}]"
if [ -n "$APK" ]; then
  echo "stat         : $(ls -la "$APK" 2>&1)"
  echo "sha256       : $(toybox sha256sum "$APK" 2>&1 | cut -d' ' -f1)"
  echo "app dir      : $(ls -la "${APK%/*}" 2>&1 | head -6)"
fi
echo "--- /data/app top level ---"
ls -la /data/app/ 2>&1 | head -8
echo "--- packages.list entry ---"
grep -n "$P" /data/system/packages.list 2>&1 | head -3
echo "--- /data/app/vmdl* sessions (leftover installs) ---"
ls -la /data/app/vmdl* 2>&1 | head -5
echo "--- free space ---"
df -h /data 2>&1 | tail -2
