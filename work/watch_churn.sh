#!/bin/sh
# watch_churn.sh — 长时间只读观察设备分配状态（**绝不点火，绝对安全**）
#
# 目的：回答"安静窗口到底还存不存在"。app 侧的可行策略之一就是
#   「只在 pgalloc 低的时候点火，否则等下一次机会」
# 但这要求那个低点真的会出现。本脚本就是量化"低点出现的频率与幅度"。
#
# 只做三件事：读 /proc/vmstat、/proc/meminfo、/proc 的进程数。不写设备、不跑 exploit。
#
# 用法： sh watch_churn.sh <分钟> [采样间隔秒]
# 产出： work/churn/churn_<ts>.tsv，列：ts bootid pgalloc_per_s memfree_kb procs

MIN="${1:-20}"
IV="${2:-10}"
OUTDIR="churn"
mkdir -p "$OUTDIR"
F="$OUTDIR/churn_$(date +%m%d_%H%M).tsv"
printf 'ts\tbootid\tpgalloc_per_s\tmemfree_kb\tprocs\n' > "$F"

shq() { MSYS_NO_PATHCONV=1 adb shell "$1" 2>&1 | tr -d '\r'; }
bootid() {
  b=$(shq 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | cut -c1-8)
  case "$b" in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) echo "$b" ;; *) echo "" ;; esac
}
rate() {   # 两个 /proc/vmstat 采样点的 pgalloc_* 增量 / 间隔
  a=$(shq 'grep -E "^pgalloc" /proc/vmstat | awk "{s+=\$2} END{print s}"')
  sleep "$IV"
  b=$(shq 'grep -E "^pgalloc" /proc/vmstat | awk "{s+=\$2} END{print s}"')
  [ -n "$a" ] && [ -n "$b" ] && echo $(( (b - a) / IV )) || echo 0
}

N=$(( MIN * 60 / IV ))
echo "[watch] $MIN 分钟 / 每 ${IV}s 一次 = $N 个采样 -> $F  （只读，不点火）"
i=1
while [ $i -le "$N" ]; do
  R=$(rate)
  M=$(shq 'grep -oE "MemFree: *[0-9]+" /proc/meminfo' | grep -oE '[0-9]+')
  P=$(shq 'ls /proc 2>/dev/null | grep -cE "^[0-9]+$"')
  B=$(bootid)
  printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%H:%M:%S)" "$B" "$R" "$M" "$P" >> "$F"
  printf '%s boot=%s pgalloc/s=%-6s memfree=%skB procs=%s\n' "$(date +%H:%M:%S)" "$B" "$R" "$M" "$P"
  i=$((i+1))
done

echo
echo "=== 汇总 ==="
awk -F'\t' 'NR>1 {n++; s+=$3; if ($3<mn||n==1) mn=$3; if ($3>mx) mx=$3; if ($3<=80) lo++} END {
  printf "样本=%d  最小=%s  中位附近均值=%d  最大=%s  ≤80 的样本=%d (%d%%)\n", n, mn, s/n, mx, lo, lo*100/n
}' "$F"
echo "文件：$F"
