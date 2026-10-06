#!/system/bin/sh
# AFU run: the BFU-proven shape (FLUSH=1 PRESTEAL=0), from an UNLOCKED device.
cd /data/local/tmp || exit 1
L=/data/local/tmp/afu10_$$.log
rm -f "$L" su glroot.sock glroot.info
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_FLUSH=1 GHOSTLOCK_PRESTEAL=0 \
 GHOSTLOCK_CHILD_EXIT_SECS=45 nohup ./gl129 >>"$L" 2>&1 </dev/null &)
sleep 55
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "rootprobe=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
grep -aE 'reclaim:|pool\(|TARGET SLAB|prepare_kernel_page ok|mcast route|route won|doors open|churn' "$L" 2>/dev/null | tail -10
