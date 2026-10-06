#!/system/bin/sh
cd /data/local/tmp || exit 1
chmod 755 gl146 2>/dev/null
rm -f bfu_146.log
GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 \
  GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 \
  GHOSTLOCK_CHILD_EXIT_SECS=60 GHOSTLOCK_HANDOFF=magisk \
  setsid nohup ./gl146 >> bfu_146.log 2>&1 </dev/null &
echo "launched pid=$!"
