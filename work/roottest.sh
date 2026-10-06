#!/system/bin/sh
cd /data/local/tmp || exit 1
rm -f v18d.log
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FLUSH=1 GHOSTLOCK_CHILD_EXIT_SECS=45 \
 nohup ./gl118 >>/data/local/tmp/v18d.log 2>&1 </dev/null &)
sleep 60
R=$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)
echo "probe=[$R]"
if [ "$R" != "ROOT-OK" ]; then
  echo "not rooted; last lines:"; tail -4 v18d.log
  exit 1
fi
echo "--- 1) on-device root through the published door ---"
./su -c 'id; getenforce; id -u' </dev/null 2>&1 | tr -d '\r' | head -3
echo "--- 2) MagiskSU handoff: install a marker at /data/adb/magisk/su ---"
./su -c "mkdir -p /data/adb/magisk; printf '#!/system/bin/sh\necho MAGISKSU-TOOK-OVER uid=\$(id -u)\n' > /data/adb/magisk/su; chmod 755 /data/adb/magisk/su; ls -l /data/adb/magisk/su" </dev/null 2>&1 | tail -2
echo "--- 3) su must now be served by the marker ---"
./su -c 'true' </dev/null 2>&1 | tail -1
echo "--- 4) remove the marker; ours must come back ---"
rm -f /data/adb/magisk/su
./su -c 'echo FALLBACK-AGAIN uid=$(id -u)' </dev/null 2>&1 | tail -1
