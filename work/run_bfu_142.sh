#!/system/bin/sh
cd /data/local/tmp || exit 1
rm -f bfu_142.log su glroot.info
GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 \
  GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 \
  GHOSTLOCK_CHILD_EXIT_SECS=60 GHOSTLOCK_HANDOFF=magisk \
  setsid nohup ./gl142 >> bfu_142.log 2>&1 </dev/null &
echo "launched pid=$!"
