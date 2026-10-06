#!/system/bin/sh
# After the deliberate oops(es) from chain8, does a KNOWN-GOOD config still
# work?  If yes the machine is not poisoned and misses are retryable.
cd /data/local/tmp || exit 1
L=/data/local/tmp/exp9_$$.log
rm -f "$L" su glroot.sock glroot.info
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=1 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_FLUSH=1 GHOSTLOCK_PRESTEAL=1 \
 GHOSTLOCK_CHILD_EXIT_SECS=45 nohup ./gl129 >>"$L" 2>&1 </dev/null &)
sleep 55
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "rootprobe=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
grep -acE 'route won' "$L"
