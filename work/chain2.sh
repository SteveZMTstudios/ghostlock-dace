#!/system/bin/sh
cd /data/local/tmp || exit 1
L=/data/local/tmp/exp_$$.log
rm -f "$L" su glroot.sock glroot.info
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FLUSH=1 GHOSTLOCK_CHILD_EXIT_SECS=45 ${GL_ENV:-} \
 nohup ./gl122 >>"$L" 2>&1 </dev/null &)
sleep 55
echo "log=$L"
echo "root=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
grep -aE 'route won|mroute done|prepare_kernel_page ok|doors open|TARGET SLAB|direct map' "$L" 2>/dev/null | tail -8
