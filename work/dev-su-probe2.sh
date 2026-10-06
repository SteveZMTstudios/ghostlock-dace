#!/system/bin/sh
# dev-su-probe2.sh -- align the daemon log with a uid-2000 attempt, and inspect
# the tmpfs/.magisk layout magiskd expects (BBPATH, WORKERDIR).
MT=/debug_ramdisk
echo "== .magisk layout (what magiskd wants: .magisk/{config,worker,busybox,device,rootdir}) =="
ls -laZ "$MT/.magisk" 2>&1
echo "-- busybox path type --"
ls -ld "$MT/.magisk/busybox" 2>&1
echo "-- tmpfs root --"
ls -la "$MT" 2>&1
echo "== log size before =="
wc -c /cache/magisk.log 2>&1
echo "== a marker so we can align =="
echo "--- MARKER $(date +%H:%M:%S) ---" >>/cache/magisk.log 2>&1
echo "marker written rc=$?"
echo "== done =="
