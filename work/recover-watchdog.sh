#!/usr/bin/env bash
# Watchdog: the moment the watch returns on adb, STOP the boot-path retry loop
# (so it cannot drain the battery / re-fire), and capture failure evidence.
# Long window: the operator must charge the watch first.
S="-s C101X36101815"; export MSYS_NO_PATHCONV=1
OUT="e:/Users/Documents/Agent Workspace/security-audit/work/recover.log"
: > "$OUT"
echo "$(date '+%F %T') watchdog armed (long window)" >> "$OUT"
beat=0
for i in $(seq 1 17280); do   # ~24h at 5s
  if timeout 5 adb $S get-state 2>/dev/null | grep -q device; then
    echo "$(date '+%F %T') device ONLINE" >> "$OUT"
    sleep 10   # let adbd/framework settle
    # 1. stop the loop: disable the app's boot receiver entirely
    timeout 15 adb $S shell 'pm disable-user --user 0 io.github.ghostlock.dace' >> "$OUT" 2>&1
    timeout 15 adb $S shell 'am force-stop io.github.ghostlock.dace' >> "$OUT" 2>&1
    # 2. belt & braces: if AFU, clear the arm + budget in prefs
    timeout 10 adb $S shell 'run-as io.github.ghostlock.dace sh -c "sed -i s/name=\"retry_budget\" value=\"[0-9]*\"/name=\"retry_budget\" value=\"0\"/ /data/user_de/0/io.github.ghostlock.dace/shared_prefs/ghostlock.jailbreak.xml 2>/dev/null"' >> "$OUT" 2>&1
    # 3. evidence
    echo "--- state ---" >> "$OUT"
    timeout 10 adb $S shell 'getprop sys.boot_completed; getenforce; cat /proc/sys/kernel/random/boot_id; uptime; dumpsys battery 2>/dev/null | grep -E "level|status"' >> "$OUT" 2>&1
    echo "--- pstore oops ---" >> "$OUT"
    timeout 12 adb $S shell 'grep -aoE "Comm: [^ ]+|pc : [^ ]+|Unable to handle[^\n]*" /sys/fs/pstore/dmesg-ramoops-0 2>/dev/null | head -8' >> "$OUT" 2>&1
    echo "--- app state ---" >> "$OUT"
    timeout 10 adb $S shell 'pm list packages -d | grep ghostlock; dumpsys package io.github.ghostlock.dace 2>/dev/null | grep -m1 enabled' >> "$OUT" 2>&1
    echo "$(date '+%F %T') recovery actions done" >> "$OUT"
    break
  fi
  beat=$((beat+1))
  if [ $((beat % 120)) -eq 0 ]; then echo "$(date '+%F %T') still waiting" >> "$OUT"; fi
  sleep 5
done
echo "$(date '+%F %T') watchdog exit" >> "$OUT"
