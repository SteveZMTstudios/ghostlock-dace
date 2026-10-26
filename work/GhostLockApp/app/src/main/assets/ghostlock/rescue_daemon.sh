# rescue_daemon.sh -- spawned by the APP through the root channel at
# `doors open`, i.e. at the only moment the channel is root and answering.
# It outlives both the payload and the handoff, so `debug_su` still has a
# root pipe after the run.  NOTHING in the payload changes: this is an
# ordinary detached shell that inherited root.
#
# NOTE: a first version used `end=$(( $(date +%s) + 1800 ))` and never ran
# its body at all (measured 22:13: the daemon was alive, .dbgpid written,
# no request ever served).  A plain counter has no such dependency.
# ~9000 x 0.2 s = 30 minutes, then it removes itself and debug_su.
echo $$ > $H/.dbgpid
: > $H/.dbgreq; : > $H/.dbgout; : > $H/.dbgstate
i=0
while [ $i -lt 9000 ]; do
  if [ -s $H/.dbgreq ]; then
    n=$(head -1 $H/.dbgreq)
    tail -n +2 $H/.dbgreq > $H/.dbgcmd
    sh $H/.dbgcmd > $H/.dbgout 2>&1
    echo "$n $?" > $H/.dbgstate
    : > $H/.dbgreq
  fi
  i=$((i+1))
  sleep 0.2
done

rm -f $H/.dbgreq $H/.dbgout $H/.dbgstate $H/.dbgpid /data/local/tmp/debug_su
