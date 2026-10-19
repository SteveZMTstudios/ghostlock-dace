#!/system/bin/sh
APK=$(pm path io.github.ghostlock.dace | sed -n 's/^package://p' | head -1)
BIN="$(dirname "$APK")/lib/arm/libghostlock64.so"
echo "bin=$BIN"
GHOSTLOCK_HOME=/data/local/tmp "$BIN" --connect -c 'rm -f /data/adb/magisk/su; echo rm_rc=$?; ls /data/adb/magisk | tr "\n" " "'
echo
GHOSTLOCK_HOME=/data/local/tmp "$BIN" --connect -c 'id'
