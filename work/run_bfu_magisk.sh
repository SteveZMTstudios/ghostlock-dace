#!/system/bin/sh
cd /data/local/tmp || exit 1
rm -f bfu_mag.log su glroot.info
GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 \
  GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_HANDOFF=magisk \
  setsid nohup ./gl130 >> bfu_mag.log 2>&1 </dev/null &
echo "launched pid=$!"
