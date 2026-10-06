#!/system/bin/sh
# A/B for the fix: THESE ARE THE EXACT SETTINGS THAT PANICKED BEFORE
# (PRESTEAL=0 FLUSH=0 at BFU, 01:47).  If the only change -- taking the
# /proc/slabinfo read out of the pcp_shaping-free -> target-free span -- makes
# this pass, then that read was what broke the LIFO ordering.
cd /data/local/tmp || exit 1
L=/data/local/tmp/exp7_$$.log
rm -f "$L"
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_FLUSH=0 GHOSTLOCK_PRESTEAL=0 \
 GHOSTLOCK_CHILD_EXIT_SECS=50 nohup ./gl123 >>"$L" 2>&1 </dev/null &)
sleep 58
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "rootprobe=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
grep -aE 'reclaim:|pool\(|TARGET SLAB|prepare_kernel_page ok|route won|doors open' "$L" 2>/dev/null | tail -8
