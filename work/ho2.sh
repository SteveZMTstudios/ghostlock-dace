#!/system/bin/sh
cd /data/local/tmp || exit 1
echo "--- reachability of the handoff paths for an UNPRIVILEGED caller (uid=$(id -u)) ---"
for p in /debug_ramdisk /sbin /system/bin /data/adb /data/adb/magisk; do
  echo "  $p: $(ls -ld $p 2>&1 | tr -s ' ' | cut -d' ' -f1,3,4)"
done
echo "--- ours, before any manager exists ---"
./su -c 'echo OUR-LISTENER uid=$(id -u)' </dev/null 2>&1 | tail -1
echo "--- install a MagiskSU-shaped marker at /debug_ramdisk/su (what Magisk 24+ mounts) ---"
./su -c "printf '#!/system/bin/sh\necho MAGISKSU-TOOK-OVER uid=\$(id -u) args=\$@\n' > /debug_ramdisk/su; chmod 755 /debug_ramdisk/su; ls -l /debug_ramdisk/su" </dev/null 2>&1 | tail -1
echo "--- an unprivileged caller must now be served by it ---"
./su -c 'true' </dev/null 2>&1 | tail -1
echo "--- clean up: remove both markers, ours must come back ---"
./su -c 'rm -f /debug_ramdisk/su /data/adb/magisk/su' </dev/null >/dev/null 2>&1
./su -c 'echo OUR-LISTENER-AGAIN uid=$(id -u)' </dev/null 2>&1 | tail -1
