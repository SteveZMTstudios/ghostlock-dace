#!/system/bin/sh
# The configuration that ALWAYS panics (FLUSH=0, PRESTEAL=0), used here as a
# test of the panic_on_oops=0 hypothesis: if an oops now kills only this task,
# the device must survive with its bootid unchanged.
cd /data/local/tmp || exit 1
L=/data/local/tmp/exp8_$$.log
rm -f "$L"
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_FLUSH=0 GHOSTLOCK_PRESTEAL=0 \
 GHOSTLOCK_CHILD_EXIT_SECS=30 nohup ./gl129 >>"$L" 2>&1 </dev/null &)
sleep 45
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "gl_alive=$(ps -A -o NAME 2>/dev/null | grep -c '^gl')"
grep -aE 'reclaim:|TARGET SLAB|prepare_kernel_page ok|mcast route seq' "$L" 2>/dev/null | tail -4
