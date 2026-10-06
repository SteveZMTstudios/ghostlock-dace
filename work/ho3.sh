#!/system/bin/sh
cd /data/local/tmp || exit 1
echo "--- baseline: ours ---"
./su -c 'echo OUR-LISTENER uid=$(id -u)' </dev/null 2>&1 | tail -1
echo "--- drop a MagiskSU-shaped marker at /data/adb/magisk/su (as root) ---"
./su -c "mkdir -p /data/adb/magisk; printf '#!/system/bin/sh\necho MAGISKSU-TOOK-OVER uid=\$(id -u) args=\$*\n' > /data/adb/magisk/su; chmod 755 /data/adb/magisk/su; ls -l /data/adb/magisk/su" </dev/null 2>&1 | tail -1
echo "--- NOTE: /data/adb is 0700, so an unprivileged caller cannot see it; open it TEMPORARILY to prove the dispatch ---"
./su -c 'chmod 755 /data/adb' </dev/null >/dev/null 2>&1
echo "--- su must now be served by the marker ---"
./su -c 'true' </dev/null 2>&1 | tail -1
echo "--- restore /data/adb to 0700 and remove the marker ---"
./su -c 'rm -f /data/adb/magisk/su; chmod 700 /data/adb; ls -ld /data/adb' </dev/null 2>&1 | tail -1
echo "--- ours must come back ---"
./su -c 'echo OUR-LISTENER-AGAIN uid=$(id -u)' </dev/null 2>&1 | tail -1
