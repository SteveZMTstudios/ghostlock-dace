#!/system/bin/sh
cd /data/local/tmp || exit 1
rm -f bfu_144.log su glroot.info .gl_ticks.log
GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=3 \
  GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 \
  GHOSTLOCK_CHILD_EXIT_SECS=60 GHOSTLOCK_TICK_LOG=1 GHOSTLOCK_HANDOFF=magisk \
  setsid nohup ./gl144 >> bfu_144.log 2>&1 </dev/null &
echo "launched pid=$!"
