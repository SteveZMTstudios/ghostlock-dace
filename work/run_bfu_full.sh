#!/system/bin/sh
# 修正后的 BFU 完整链路：默认 W2 + CHILD_EXIT_SECS（payload 轮询）+ MagiskSU 接手
cd /data/local/tmp || exit 1
rm -f bfu_full.log su glroot.info
GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 \
  GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 \
  GHOSTLOCK_CHILD_EXIT_SECS=60 GHOSTLOCK_HANDOFF=magisk \
  setsid nohup ./gl130 >> bfu_full.log 2>&1 </dev/null &
echo "launched pid=$!"
