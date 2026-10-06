#!/bin/bash
# shellbench.sh -- one shell-domain ignition, with the safety gates built in.
#
#   work/shellbench.sh run <bin-on-device> [KEY=VAL ...]
#   work/shellbench.sh health
#
# Design rules (Steve, 2026-10-05):
#   * asserts the attached device is `dace` before anything else
#   * pre- and post-health gate: Bluetooth crashed-count, enforce/checkreqprot,
#     boot_id, system_server/zygote alive.  A failed attempt reboots the watch,
#     so the post gate is not optional.
#   * touches only /data (/data/local/tmp).  NEVER a partition, NEVER persist.
#   * one ignition per invocation; the caller inspects the CSV row before the next.
set -o pipefail
export MSYS_NO_PATHCONV=1
ROOT="E:/Users/Documents/Agent Workspace/security-audit/work"
CSV="$ROOT/shellbench-results.csv"
WAIT_MAX="${WAIT_MAX:-420}"

SERIAL="${ANDROID_SERIAL:-}"
[ -n "$SERIAL" ] || SERIAL="$(adb devices -l 2>/dev/null | awk '/ device /{print $1}' | head -1)"
[ -n "$SERIAL" ] || { echo "REFUSING: no adb device" >&2; exit 5; }
export ANDROID_SERIAL="$SERIAL"
dev="$(timeout 20 adb shell getprop ro.product.device 2>/dev/null | tr -d '\r')"
[ "$dev" = "dace" ] || { echo "REFUSING: device is '$dev', not dace" >&2; exit 5; }

sh_() { timeout 90 adb shell "$1" 2>&1 | tr -d '\r'; }

gate() {  # $1 = label
  local bi up enf cr st mem
  bi=$(sh_ 'cat /proc/sys/kernel/random/boot_id')
  up=$(sh_ 'cut -d" " -f1 /proc/uptime')
  enf=$(sh_ 'getenforce')
  cr=$(sh_ 'dumpsys bluetooth_manager 2>/dev/null | grep -o "Bluetooth crashed [0-9]* times"')
  st=$(sh_ 'dumpsys bluetooth_manager 2>/dev/null | grep -m1 "^  state:"')
  mem=$(sh_ 'grep MemFree /proc/meminfo')
  echo "[$1] boot_id=$bi uptime=${up%s} selinux=$enf  $cr  $st  $mem"
  echo "$bi|$up|$enf|$cr"
}

cmd="${1:-run}"; shift || true

if [ "$cmd" = "health" ]; then gate health; exit 0; fi

BIN="${1:-gl208}"; shift || true
OVERRIDES="$*"

# ---- pre gate -------------------------------------------------------------
gate pre
PRE_BI="$(sh_ 'cat /proc/sys/kernel/random/boot_id' | head -1)"
echo "[pre] boot_id(pre)=$PRE_BI"

# ---- recipe ---------------------------------------------------------------
cp "$ROOT/recipe/dace-5.15.144.env" /tmp/recipe.trial.env
for kv in $OVERRIDES; do
  k="${kv%%=*}"
  if grep -qE "^${k}=" /tmp/recipe.trial.env; then
    sed -i "s|^${k}=.*|${kv}|" /tmp/recipe.trial.env
  else
    printf '\n%s\n' "$kv" >> /tmp/recipe.trial.env
  fi
done
echo "recipe overrides: ${OVERRIDES:-(none)}"
adb push /tmp/recipe.trial.env /data/local/tmp/recipe.env >/dev/null 2>&1
adb push "$ROOT/dev-run208.sh" /data/local/tmp/run.sh >/dev/null 2>&1
adb shell 'chmod 755 /data/local/tmp/run.sh; rm -f /data/local/tmp/gl.out; sync' >/dev/null 2>&1

# ---- fire -----------------------------------------------------------------
TS="$(date +%Y-%m-%d_%H%M%S)"
D="$ROOT/shellbench-$TS"; mkdir -p "$D"
echo "== firing $BIN  at $TS =="
sh_ "cd /data/local/tmp && setsid ./run.sh $BIN >/dev/null 2>&1 & sleep 2; ps -A -o PID,NAME | grep -c $BIN" >/dev/null

# ---- wait: exit, or reboot ------------------------------------------------
t=0
verdict="timeout"
while [ $t -lt "$WAIT_MAX" ]; do
  sleep 10; t=$((t+10))
  bi=$(sh_ 'cat /proc/sys/kernel/random/boot_id')
  if [ "$bi" != "$PRE_BI" ]; then verdict="PANIC/REBOOT"; break; fi
  alive=$(sh_ "ps -A -o NAME | grep -c '^$BIN\$'")
  if [ "$alive" = "0" ]; then verdict="exited"; break; fi
done
echo "== verdict: $verdict (t=${t}s) =="

# ---- collect --------------------------------------------------------------
sh_ 'cat /data/local/tmp/gl.out'                        > "$D/gl.out.txt"
sh_ 'cat /sys/fs/pstore/console-ramoops-0 2>/dev/null'  > "$D/console-ramoops.txt"
sh_ 'cat /sys/fs/pstore/dmesg-ramoops-0 2>/dev/null'    > "$D/dmesg-ramoops.txt"
POST="$(gate post)"

pc=$(grep -m1 -E "^<4>\[.*\] pc : " "$D/dmesg-ramoops.txt" 2>/dev/null | sed 's/.*pc : //')
comm=$(grep -m1 -E "Comm: " "$D/dmesg-ramoops.txt" 2>/dev/null | sed 's/.*Comm: //;s/ Tainted.*//')
w1=$(grep -c "enforce=0 -- write LANDED" "$D/gl.out.txt" 2>/dev/null)
doors=$(grep -c "doors open" "$D/gl.out.txt" 2>/dev/null)
su=$(sh_ 'ls /data/local/tmp/su 2>/dev/null | wc -l')
echo "  pc=$pc  comm=$comm  w1_landed=$w1  doors=$doors  su_published=$su"

[ -f "$CSV" ] || echo "ts,bin,overrides,verdict,t_s,pc,comm,w1_landed,doors,su_pub,tail" > "$CSV"
tail1=$(tail -1 "$D/gl.out.txt" | tr ',' ';' | cut -c1-120)
echo "$TS,$BIN,\"${OVERRIDES}\",$verdict,$t,\"$pc\",\"$comm\",$w1,$doors,$su,\"$tail1\"" >> "$CSV"
echo "== artefacts: $D =="
