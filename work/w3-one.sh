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
BIN="${BIN:-gl224}"
LOG=/data/local/tmp/gl.out
NATIVE=/data/local/tmp/.ghostlock_native.log
OUT="w3-$(date '+%m%d_%H%M%S')-$ARM"
mkdir -p "$OUT"

# A/B = the original question.  C/D = the fix candidate measured on 2026-10-08:
# with a ZERO value the store lands 8 bytes off its nominal target (arm A: page
# HIT, seccomp unchanged), and a NON-ZERO value is not usable because `value` is
# also a POINTER in the erase relink (arm B: write fault AT 0x100000000).  So:
# keep the zero write, skip the thread_info.flags write, and move the aim 8 bytes
# -- C aims +8, D aims -8, because the direction is the one thing the two
# measurements above do not settle.
if [ "$ARM" = A ]; then
  KV="GHOSTLOCK_FAKE_SECCOMP=1;GHOSTLOCK_W3_MODE_VALUE=0"
elif [ "$ARM" = B ]; then
  KV="GHOSTLOCK_FAKE_SECCOMP=1;GHOSTLOCK_W3_MODE_VALUE=0x100000000"
elif [ "$ARM" = C ]; then
  KV="GHOSTLOCK_FAKE_SECCOMP=1;GHOSTLOCK_W3_MODE_VALUE=0;GHOSTLOCK_W3_MODE_ONLY=1;GHOSTLOCK_W3_AIM_DELTA=8"
elif [ "$ARM" = D ]; then
  KV="GHOSTLOCK_FAKE_SECCOMP=1;GHOSTLOCK_W3_MODE_VALUE=0;GHOSTLOCK_W3_MODE_ONLY=1;GHOSTLOCK_W3_AIM_DELTA=-8"
else
  echo "[fatal] unknown arm '$ARM'"; exit 2
fi

sh_() { timeout 30 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb $SERIAL get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
# MSYS path landmine, 5th occurrence in this project.  MSYS_NO_PATHCONV=1 is
# REQUIRED so adb does not mangle DEVICE paths, but it also switches OFF Git
# Bash's translation of HOST paths -- so `adb push /e/Users/...` hands adb a
# unix path Windows cannot resolve and the push fails.  Measured 2026-10-08
# 12:41: "adb: error: cannot stat '/e/Users/.../recipe.env'", which is why the
# arm-B attempt silently ran with arm A's recipe.  Convert explicitly.
push_recipe() {
  # LOUD and verified.  Measured 2026-10-08 12:30: a silent `adb push ... >/dev/null
  # 2>&1` left the PREVIOUS arm's recipe on the device while the launcher's log
  # said "arm B" -- the run would have been filed under the wrong arm.  So: remove
  # the target first (the sweep does; a stale root-owned copy is not overwritable
  # by the shell user), keep the output, require "1 file pushed", retry, and let
  # the caller verify the value by name.
  for a in 1 2 3; do
    sh_ "rm -f /data/local/tmp/recipe.env" >/dev/null 2>&1
    out="$(timeout 90 adb $SERIAL push "$R_HOST" /data/local/tmp/recipe.env 2>&1 | tr -d "\r")"
    printf '%s' "$out" | grep -q "1 file pushed" && { echo "[push] ok (try $a)"; return 0; }
    echo "[push] try $a failed: $out"
    sleep 2
  done
  return 1
}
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
PUSH_ROOT="$(printf '%s' "$PWD" | sed 's|^/\([a-zA-Z]\)/|\U\1:/|')"
R_HOST="$PUSH_ROOT/$OUT/recipe.env"
cp recipe/dace-5.15.144.env "$R_HOST"
for kv in "GHOSTLOCK_PAIRS=48" "GHOSTLOCK_PRESTEAL_PAIRS=40" "GHOSTLOCK_W2_SECOND=" \
          "GHOSTLOCK_KEEP_PERMISSIVE=1" ${KV//;/ }; do
  k="${kv%%=*}"
  if grep -qE "^${k}=" "$R_HOST"; then sed -i "s|^${k}=.*|${kv}|" "$R_HOST"; else printf '%s\n' "$kv" >> "$R_HOST"; fi
done
push_recipe || { echo "[fatal] recipe push failed"; exit 6; }
# ARM VERIFICATION, on the DEVICE, by name -- never from the launcher.
#
# Measured 2026-10-08 12:06: the arm-B temporary file on the host was correct
# (GHOSTLOCK_W3_MODE_VALUE=0x100000000 at line 133) but the device still held
# the arm-A value, i.e. the push had failed silently -- and the launcher's own
# log said "arm B".  An arm that is only asserted by the launcher is not
# asserted at all: this is the same failure that produced the fabricated
# DOORS-OPEN earlier (a verdict read from the wrong place).
dev_w3="$(sh_ "sed -n 's/^GHOSTLOCK_W3_MODE_VALUE=//p' /data/local/tmp/recipe.env | head -1")"
# Extract the value up to the next ';' -- ${KV##*PREFIX} swallows the following
# keys when KV carries more than one, which made arm C compare
# "0" against "0;GHOSTLOCK_W3_MODE_ONLY=1;..." and refuse a perfectly good run
# (measured 12:57; the guard refusing is correct, the extractor was wrong).
want_w3="$(printf '%s' "$KV" | tr ';' '\n' | sed -n 's/^GHOSTLOCK_W3_MODE_VALUE=//p' | head -1)"
echo "[recipe] dev_w3_mode='$dev_w3' want='$want_w3'  $(sh_ 'grep -hE "^(GHOSTLOCK_FAKE_SECCOMP|GHOSTLOCK_PRESTEAL|GHOSTLOCK_PAIRS)=" /data/local/tmp/recipe.env' | tr '\n' ' ')"
if [ "$dev_w3" != "$want_w3" ]; then
  echo "[fatal] arm not in force on the device (arm=$ARM) -- refusing to measure"
  exit 6
fi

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
# The log IS the criterion, and this tablet drops off adb on its own (3 times on
# 2026-10-08).  Measured 12:25: the link went down during the archive step, the
# log came back at 42 bytes, and the verdict then read "fake_seccomp=0 w3_ran=0"
# -- i.e. a MISSING LOG was reported as "the instrument never installed", which is
# exactly the class of fabricated verdict this project keeps having to undo.  So:
# retry, and mark the attempt unusable when the log is implausibly small.
log_ok=0
for i in $(seq 1 6); do
  for j in $(seq 1 20); do online && break; sleep 3; done
  sh_ "cat $LOG" > "$OUT/gl.log" 2>/dev/null
  sz=$(wc -c < "$OUT/gl.log" 2>/dev/null || echo 0)
  [ "${sz:-0}" -ge 400 ] && { log_ok=1; break; }
  echo "[archive] log read try $i gave ${sz:-0} bytes; retrying"
  sleep 5
done
[ "$log_ok" = 0 ] && echo "[archive] WARNING: log unreadable -- verdict below is NOT usable"
timeout 30 adb $SERIAL shell "cat $NATIVE" > "$OUT/native.log" 2>/dev/null
timeout 30 adb $SERIAL shell "cat /sys/fs/pstore/dmesg-ramoops-0" > "$OUT/ramoops.txt" 2>/dev/null

# ---- verdict --------------------------------------------------------------
fake=$(grep -ac "fake seccomp: installed" "$OUT/gl.log" 2>/dev/null || echo 0)
w3ran=$(grep -ac "W3: TIF_SECCOMP+mode" "$OUT/gl.log" 2>/dev/null || echo 0)
landed=$(grep -acE "W3 beacon: THE TASK WE WROTE|child seccomp fully bypassed" "$OUT/gl.log" 2>/dev/null || echo 0)
missed=$(grep -ac "W3 seccomp clear failed" "$OUT/gl.log" 2>/dev/null || echo 0)
secc=$(grep -ahoE "lead_seccomp=[0-9-]+" "$OUT/gl.log" 2>/dev/null | tail -1)
pc=$(python crash-parse.py "$OUT" 2>/dev/null | sed -n 's/.*fatal pc = \(.*\)   .*/\1/p' | tail -1)
[ -z "${pc:-}" ] && pc="$(grep -ahoE 'rt_mutex_adjust_prio_chain\+0x[0-9a-f]+' "$OUT/ramoops.txt" 2>/dev/null | tail -1)"

echo "[verdict] arm=$ARM result=$res log_ok=$log_ok fake_seccomp=$fake w3_ran=$w3ran landed=$landed missed=$missed ${secc:-} ${pc:+pc=$pc}"
echo "[out] $OUT"
