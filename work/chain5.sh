#!/system/bin/sh
# Upstream reclaim shape: NO presteal burst, NO flush burst.  Upstream's own
# prepare() has exactly: pcp_shaping send -> pin_to_core -> close pre/post/spray
# memfds -> close pcp_shaping sockets -> yields -> close(leak fd) -> reclaim.
# The port inserted a ~1040-block presteal release into the slot between the
# shaping free and the target free, which is where upstream has nothing.
cd /data/local/tmp || exit 1
L=/data/local/tmp/exp5_$$.log
rm -f "$L" su glroot.sock glroot.info
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_PRESTEAL=0 GHOSTLOCK_FLUSH=0 \
 GHOSTLOCK_CHILD_EXIT_SECS=50 nohup ./gl122 >>"$L" 2>&1 </dev/null &)
sleep 58
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "rootprobe=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
grep -aE 'reclaim:|TARGET SLAB|prepare_kernel_page ok|route won|doors open|early collision' "$L" 2>/dev/null | tail -8
