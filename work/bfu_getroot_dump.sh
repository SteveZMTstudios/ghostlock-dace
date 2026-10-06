#!/bin/sh
# bfu_getroot_dump.sh — BFU 取 root 并【立刻】抓 root-only 证据（主机侧）
#
# 目的（2026-10-02）：pstore 里有上一次 panic 的完整调用栈（dropbox 副本被裁，
# 拿不到 BUG() 在哪一行）；pstore 是 root-only，所以只能在"BFU 拿到 root 的那几秒"
# 里抢。同时抓 pagetypeinfo / kpageflags 等分配器证据。
#
# 用法： sh bfu_getroot_dump.sh [二进制] [标签]

BIN="${1:-gl145}"
TAG="${2:-p1}"
OUT="dump_$TAG"
mkdir -p "$OUT"
shq() { MSYS_NO_PATHCONV=1 adb shell "$1" 2>&1 | tr -d '\r'; }

shq 'dumpsys user 2>/dev/null | grep -m1 State:; echo "enforce=$(cat /sys/fs/selinux/enforce) bootid=$(cat /proc/sys/kernel/random/boot_id | cut -c1-8)"' | tee "$OUT/state.txt"

shq "cd /data/local/tmp && chmod 755 ./$BIN 2>/dev/null; rm -f tick_$TAG.log .gl_ticks.log; (GHOSTLOCK_CE=locked GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FORCE_W1=1 GHOSTLOCK_CHILD_EXIT_SECS=60 GHOSTLOCK_TICK_LOG=1 GHOSTLOCK_HANDOFF=magisk setsid nohup ./$BIN >> tick_$TAG.log 2>&1 </dev/null &); echo launched" | tee -a "$OUT/state.txt"

while [ -z "$BOOT0" ]; do
  B0=$(shq 'cat /proc/sys/kernel/random/boot_id' | cut -c1-8)
  case "$B0" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) BOOT0="$B0" ;;
    *) echo "waiting for device (bootid read: '$B0')"; sleep 5 ;;
  esac
done
echo "boot0=$BOOT0" | tee -a "$OUT/state.txt"
GOT=0
i=0
while [ $i -lt 150 ]; do
  i=$((i + 3))
  sleep 3
  B=$(shq 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | cut -c1-8)
  # Only a well-formed hex bootid counts: an adb hiccup ("error: c",
  # "no devices/emulators found") used to be read as a reboot and aborted the
  # whole run with a bogus "PANIC/REBOOT" line.  Cost two runs on 2026-10-02.
  case "$B" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) continue ;;
  esac
  case "$B" in
    "$BOOT0") ;;
    *) echo "t+${i}s PANIC/REBOOT ($BOOT0 -> $B)" | tee -a "$OUT/state.txt"; break ;;
  esac
  if [ "$GOT" = "0" ]; then
    R=$(shq 'cd /data/local/tmp && timeout 4 ./su -c "echo ROK" </dev/null 2>/dev/null | tail -1')
    if [ "$R" = "ROK" ]; then
      GOT=1
      echo "t+${i}s ROOT -- dumping pstore + allocator state NOW" | tee -a "$OUT/state.txt"
      shq "cd /data/local/tmp && ./su -c 'ls -la /sys/fs/pstore > /data/local/tmp/${TAG}_pstore_ls.txt 2>&1; \
           cat /sys/fs/pstore/console-ramoops-0 > /data/local/tmp/${TAG}_console_ramoops.txt 2>&1; \
           for f in /sys/fs/pstore/dmesg-ramoops-*; do echo \"=== \$f ===\" >> /data/local/tmp/${TAG}_dmesg_ramoops.txt; \
             cat \"\$f\" >> /data/local/tmp/${TAG}_dmesg_ramoops.txt 2>&1; done; \
           cat /proc/pagetypeinfo > /data/local/tmp/${TAG}_pagetypeinfo.txt 2>&1; \
           cat /proc/buddyinfo > /data/local/tmp/${TAG}_buddyinfo.txt 2>&1; \
           cat /proc/slabinfo > /data/local/tmp/${TAG}_slabinfo.txt 2>&1; \
           id; echo DUMPED; sync' </dev/null" | tee -a "$OUT/state.txt"
      for f in pstore_ls console_ramoops dmesg_ramoops pagetypeinfo buddyinfo slabinfo; do
        MSYS_NO_PATHCONV=1 adb pull "/data/local/tmp/${TAG}_$f.txt" "$OUT/$f.txt" >/dev/null 2>&1
      done
      MSYS_NO_PATHCONV=1 adb pull "/data/local/tmp/.gl_ticks.log" "$OUT/ticks.txt" >/dev/null 2>&1
      MSYS_NO_PATHCONV=1 adb pull "/data/local/tmp/tick_$TAG.log" "$OUT/run.log" >/dev/null 2>&1
      echo "t+${i}s dumps pulled" | tee -a "$OUT/state.txt"
      break
    fi
  fi
done
shq 'echo "final: bootid=$(cat /proc/sys/kernel/random/boot_id | cut -c1-8) enforce=$(cat /sys/fs/selinux/enforce) su=$(cd /data/local/tmp && ls su 2>/dev/null | wc -l)"' | tee -a "$OUT/state.txt"
echo "artifacts: $OUT/"
