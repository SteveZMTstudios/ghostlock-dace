#!/usr/bin/env bash
# 单发，前台；事件驱动，等日志出现终态行即退出（无固定轮询次数）。
# usage: shot.sh "<runner_env>" <tag>
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"; PKG=io.github.ghostlock.dace
OVR="$1"; TAG="${2:-run}"
L="/data/local/tmp/.ghostlock_native.log"
OUT="E:/Users/Documents/Agent Workspace/security-audit/work/s-${TAG}.log"

BOOT0=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')
adb $SER shell "am force-stop $PKG" >/dev/null 2>&1
adb $SER shell "rm -f $L" >/dev/null 2>&1
bash shizuku-start.sh >/dev/null 2>&1
ARGS="--ez autorun true --es route shizuku"
[ -n "$OVR" ] && ARGS="$ARGS --es runner_env '$OVR'"
adb $SER shell "am start -n $PKG/.RunActivity $ARGS" >/dev/null 2>&1
printf 'fired %s  ovr=[%s]  boot=%s\n' "$(date +%H:%M:%S)" "$OVR" "$BOOT0"

# 事件驱动：tail -F 日志，第一条终态行出现即返回（硬上限 6 分钟防挂死）
EV=$(timeout 360 bash -c "adb $SER shell 'tail -F $L 2>/dev/null' | grep -m1 -aE 'exploit complete|Write [12] failed|NO root channel reachable|doors open'")
printf 'event: %s\n' "${EV:-<(none / timeout)>}"

BOOT1=$(adb $SER shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r')
[ "$BOOT1" != "$BOOT0" ] && echo "!! PANIC_REBOOT -> $BOOT1"

adb $SER shell "cat $L" 2>/dev/null | tr -d '\r' > "$OUT"
echo "--- 判据 ---"
grep -aE "consumer thread tid|mcast route enter walk#|route won|write LANDED|Write [12] failed|second shot|real_cred|doors open|root channel|exploit complete|beacon|W2b" "$OUT" | tail -20
echo "--- magiskd / su ---"
adb $SER shell 'ps -A -o PID,USER,NAME,LABEL 2>/dev/null|grep -i magiskd; su -c id 2>/dev/null' | tr -d '\r'
