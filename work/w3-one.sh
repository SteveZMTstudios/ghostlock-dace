#!/usr/bin/env bash
# =============================================================================
# w3-one.sh A|B -- ONE bounded W3 attempt, prints a compact verdict.
#
# Arms (both install the fake filter, so W3 actually runs -- see
# main.c install_fake_seccomp_filter):
#   A = GHOSTLOCK_W3_MODE_VALUE=0            positive control: W3 must run and
#                                            must NOT clear the filter
#   B = GHOSTLOCK_W3_MODE_VALUE=0x100000000  the gl182 fix
#
# Verdict fields come from the attempt's OWN archived log.
# Regime: requires BFU (RUNNING_LOCKED) because that is where W1/W2 land; waits
# for it, and reports the state it actually got.
# Safety: /data only.
# =============================================================================
set -u
ARM="${1:?usage: w3-one.sh A|B}"
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
BIN=gl223
LOG=/data/local/tmp/gl.out
NATIVE=/data/local/tmp/.ghostlock_native.log
OUT="w3-$(date '+%m%d_%H%M%S')-$ARM"
mkdir -p "$OUT"

if [ "$ARM" = A ]; then
  KV="GHOSTLOCK_FAKE_SECCOMP=1;GHOSTLOCK_W3_MODE_VALUE=0"
else
  KV="GHOSTLOCK_FAKE_SECCOMP=1;GHOSTLOCK_W3_MODE_VALUE=0x100000000"
fi

sh_() { timeout 30 adb shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
is_bootid() { echo "$1" | grep -qE '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'; }

# ---- wait for the device, then for BFU --------------------------------------
for i in $(seq 1 40); do
  online && [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && break
  sleep 5
done
st=""
for i in $(seq 1 24); do
  st="$(sh_ "dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1")"
  [ "$st" = "RUNNING_LOCKED" ] && break
  sleep 5
done
echo "[regime] $st (want RUNNING_LOCKED/BFU)  procs=$(sh_ 'ls -d /proc/[0-9]* 2>/dev/null | wc -l')  $(sh_ 'grep -m1 ^MemFree /proc/meminfo')"

# ---- recipe: the settled baseline + this arm's two keys --------------------
R_HOST="$PWD/$OUT/recipe.env"
cp recipe/dace-5.15.144.env "$R_HOST"
for kv in "GHOSTLOCK_PAIRS=48" "GHOSTLOCK_PRESTEAL_PAIRS=40" "GHOSTLOCK_W2_SECOND=" \
          "GHOSTLOCK_KEEP_PERMISSIVE=1" ${KV//;/ }; do
  k="${kv%%=*}"
  if grep -qE "^${k}=" "$R_HOST"; then sed -i "s|^${k}=.*|${kv}|" "$R_HOST"; else printf '%s\n' "$kv" >> "$R_HOST"; fi
done
adb push "$R_HOST" /data/local/tmp/recipe.env >/dev/null 2>&1
echo "[recipe] $(sh_ 'grep -E "^(GHOSTLOCK_FAKE_SECCOMP|GHOSTLOCK_W3_MODE_VALUE|GHOSTLOCK_PRESTEAL|GHOSTLOCK_PAIRS)=" /data/local/tmp/recipe.env' | tr '\n' ' ')"

# ---- stray cleanup (a live payload poisons the per-cpu pools) --------------
n="$(sh_ "ps -A -o NAME 2>/dev/null | grep -c '^$BIN\$'")"
if [ "${n:-0}" != "0" ]; then
  echo "[clean] $n stray $BIN"
  sh_ "pkill $BIN" >/dev/null 2>&1; sleep 3
fi

# ---- launch ---------------------------------------------------------------
sh_ "rm -f $LOG" >/dev/null 2>&1
bi0="$(sh_ 'cat /proc/sys/kernel/random/boot_id')"
is_bootid "$bi0" || { echo "[fatal] boot_id unreadable"; exit 4; }
sh_ "cd /data/local/tmp && setsid ./run.sh $BIN >/dev/null 2>&1 & sleep 2; true" >/dev/null
echo "[launch] $(date '+%H:%M:%S') boot=${bi0:0:8}"

res="timeout"; bad=0; t=0
while [ "$t" -lt 240 ]; do
  sleep 10; t=$((t + 10))
  snap="$(sh_ "echo bi=\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null); echo doors=\$(grep -c 'doors open' < $LOG 2>/dev/null); echo alive=\$(ps -A -o NAME 2>/dev/null | grep -c '^$BIN\$')")"
  gv() { printf '%s\n' "$snap" | grep -m1 "^$1=" | cut -d= -f2- | tr -d ' \r'; }
  bi="$(gv bi)"; doors="$(gv doors)"; alive="$(gv alive)"
  if ! is_bootid "$bi"; then bad=$((bad+1)); [ "$bad" -lt 3 ] && continue; res="PANIC(offline)"; break; fi
  bad=0
  [ "$bi" != "$bi0" ] && { res="PANIC(reboot)"; break; }
  case "$doors" in ''|*[!0-9]*) ;; 0) ;; *) res="DOORS-OPEN"; break ;; esac
  case "$alive" in ''|*[!0-9]*) ;; 0) res="exited"; break ;; esac
done

# ---- archive --------------------------------------------------------------
for i in $(seq 1 30); do online && break; sleep 5; done
sleep 3
sh_ "cat $LOG" > "$OUT/gl.log" 2>/dev/null
adb shell "cat $NATIVE" > "$OUT/native.log" 2>/dev/null
adb shell 'cat /sys/fs/pstore/dmesg-ramoops-0' > "$OUT/ramoops.txt" 2>/dev/null

# ---- verdict --------------------------------------------------------------
fake=$(grep -ac "fake seccomp: installed" "$OUT/gl.log" 2>/dev/null || echo 0)
w3ran=$(grep -ac "W3: TIF_SECCOMP+mode" "$OUT/gl.log" 2>/dev/null || echo 0)
landed=$(grep -acE "W3 beacon: THE TASK WE WROTE|child seccomp fully bypassed" "$OUT/gl.log" 2>/dev/null || echo 0)
missed=$(grep -ac "W3 seccomp clear failed" "$OUT/gl.log" 2>/dev/null || echo 0)
secc=$(grep -ahoE "lead_seccomp=[0-9-]+" "$OUT/gl.log" 2>/dev/null | tail -1)
pc=$(python crash-parse.py "$OUT" 2>/dev/null | sed -n 's/.*fatal pc = \(.*\)   .*/\1/p' | tail -1)
[ -z "${pc:-}" ] && pc="$(grep -ahoE 'rt_mutex_adjust_prio_chain\+0x[0-9a-f]+' "$OUT/ramoops.txt" 2>/dev/null | tail -1)"

echo "[verdict] arm=$ARM result=$res fake_seccomp=$fake w3_ran=$w3ran landed=$landed missed=$missed $secc ${pc:+pc=$pc}"
echo "[out] $OUT"
