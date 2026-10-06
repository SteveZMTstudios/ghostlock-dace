#!/bin/sh
# sweep_bfu.sh — 按假设成批扫参数（每个配置 N 个样本），用 sample_bfu.sh 定级
#
# ⛔⛔ 2026-10-02 事故脚本。**默认拒绝运行**。
# 它会连续点火，而每次点火都可能 panic + 自动重启设备；曾经在无人看管的后台跑，
# 用户看到的是"设备一直在重启"——这是不可接受的事故。
# 现在必须显式确认：
#     GL_I_AM_WATCHING=1 sh sweep_bfu.sh gl146 1
# 且**只能在人在场、逐个交互式推进时**使用；不要放进后台任务。
#
# 用法： GL_I_AM_WATCHING=1 sh sweep_bfu.sh [二进制] [每配置样本数]
#
# 设计原则：一次只动一个变量，2 个样本起步（单次成败不算证据）；
# 结果全部进 samples/samples.tsv，最后打印汇总。

if [ "$GL_I_AM_WATCHING" != "1" ]; then
  echo "⛔ 拒绝运行：本脚本会连续点火，每次都可能 panic+重启设备。" >&2
  echo "   2026-10-02 它曾在无人看管时后台运行，导致设备反复重启。" >&2
  echo "   确认人在场并接受重启：GL_I_AM_WATCHING=1 sh sweep_bfu.sh <bin> <n>" >&2
  exit 2
fi

BIN="${1:-gl146}"
S="${2:-2}"     # 每个配置的样本数

run() {
  cfg="$1"; extra="$2"
  echo
  echo "########## $cfg  (EXTRA=\"$extra\", ${S} 样本) ##########"
  EXTRA="$extra" GL_I_AM_WATCHING=1 WIN=420 sh ./sample_bfu.sh "$S" "$BIN" "$cfg"
}

run B1 "GHOSTLOCK_PRESTEAL=0"
run B1 "GHOSTLOCK_PRESTEAL=0"
run D1 "GHOSTLOCK_FLUSH=1"
run E1 "GHOSTLOCK_W2_TARGET=comm"

echo
echo "########## 汇总（末 12 行）##########"
tail -12 samples/samples.tsv
