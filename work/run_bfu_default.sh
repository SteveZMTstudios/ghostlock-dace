#!/system/bin/sh
# BFU 稳定性复测：默认 W2（不覆盖 W2_TARGET），即 02:57/18:20/AFU 成功那套
cd /data/local/tmp || exit 1
rm -f bfu_r2.log su glroot.info
GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 \
  GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 \
  setsid nohup ./gl130 >> bfu_r2.log 2>&1 </dev/null &
echo "launched pid=$!"
