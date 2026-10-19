#!/usr/bin/env bash
# Watch the app's cross-boot retry loop for the deliverable verification.
# Each boot: the app fires the app-route exploit; a lost race panics -> reboot
# -> BootReceiver re-arms within budget.  Success = a terminal token whose
# payload reports root/magisk.
#
# We log per-boot: boot_id, uptime, enforce, budget (from logcat), and any
# success marker.  Stop when Magisk is up or the budget reaches 0.
S="-s C101X36101815"; export MSYS_NO_PATHCONV=1
OUT="e:/Users/Documents/Agent Workspace/security-audit/work/loop-monitor.log"
: > "$OUT"
last_bi=""
for i in $(seq 1 200); do
  # wait up to 60s for the device
  online=0
  for k in $(seq 1 20); do
    if [ "$(timeout 5 adb $S get-state 2>/dev/null | tr -d '\r')" = "device" ]; then online=1; break; fi
    adb reconnect offline >/dev/null 2>&1
    sleep 3
  done
  if [ "$online" != "1" ]; then echo "$(date '+%H:%M:%S') offline" >> "$OUT"; sleep 10; continue; fi
  bi=$(timeout 8 adb $S shell 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null | tr -d '\r')
  [ -z "$bi" ] && { sleep 5; continue; }
  if [ "$bi" != "$last_bi" ]; then
    up=$(timeout 8 adb $S shell uptime 2>/dev/null | tr -d '\r' | sed 's/.*up //;s/,.*//')
    enf=$(timeout 8 adb $S shell getenforce 2>/dev/null | tr -d '\r')
    lg=$(timeout 12 adb $S logcat -d -s GhostLock:* 2>/dev/null | tr -d '\r')
    bud=$(printf '%s\n' "$lg" | grep -aoE 'retry budget [0-9]+ -> [0-9]+' | tail -1)
    firing=$(printf '%s\n' "$lg" | grep -ac 'arm consumed')
    term=$(printf '%s\n' "$lg" | grep -aoE 'stage=(done|rooted|ready|failed)' | tail -1)
    root=$(timeout 8 adb $S shell 'ls /data/local/tmp/su 2>/dev/null; ps -A -o NAME 2>/dev/null | grep -c magiskd' 2>/dev/null | tr -d '\r' | tr '\n' ' ')
    echo "$(date '+%H:%M:%S') NEWBOOT bi=${bi:0:8} up=${up} enf=${enf} fire=${firing} ${bud} ${term} root[${root}]" >> "$OUT"
    last_bi="$bi"
    if [ -n "$term" ] && echo "$term" | grep -qE 'done|rooted|ready'; then
      echo "SUCCESS_TOKEN $term" >> "$OUT"; break
    fi
  fi
  sleep 15
done
echo "monitor done" >> "$OUT"
