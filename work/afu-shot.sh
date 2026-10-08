#!/usr/bin/env bash
# =============================================================================
# afu-shot.sh <arm> -- ONE bounded AFU attempt, verdict from its OWN log.
#
# WHY (2026-10-08, the run that changed the AFU picture).  An AFU attempt with the
# port's verified recipe did NOT panic and did NOT fail at W1.  Its own log:
#
#   mcast route won seq=1 walk#1 lock=...   <- W1's walk won at AFU
#   [ckpt] enforce=0 -- write LANDED        <- W1's write landed
#   mcast route won seq=1 walk#2 lock=...   <- W2's first walk won too
#   [ckpt] enforce=0 -- write LANDED
#   witness[W2b: repair init_cred+8]: ... -> HIT
#   witness[W2: real_cred (fresh page)]: flags=0x400 slab=0 buddy=1 -> MISS(buddy)
#   [-] page ... is NOT ours -- REFUSING to ignite   (x5)
#   [-] second shot (fresh page) routed=0 (verified=0)
#   [-] W2 failed after 15 rounds
#
# flags=0x400 is KPF_BUDDY: the target block was FREE IN BUDDY at witness time,
# i.e. the reclaim never took it -- it did not get clobbered, it was never ours.
# So AFU is NOT "the first page never comes".  The ONE stage that fails is
# W2_SECOND_FRESH: "open a whole new stage (new spray, new page turnover)" for the
# second write, and by then the machine has already been through W1 + W2 and has
# ~13.9 MB free, so that stage's reclaim cannot reach its block.
#
# AND the witness gate turned that into a REFUSAL instead of a panic, so an AFU
# attempt is now cheap: no reboot, no panic budget, minutes of wall clock.
#
# ARMS:
#   fresh  = GHOSTLOCK_W2_SECOND=          + GHOSTLOCK_W2_SECOND_FRESH=1
#            (today's verified recipe: the second write opens a NEW page)
#   slot1  = GHOSTLOCK_W2_SECOND=realcred  + GHOSTLOCK_W2_SECOND_FRESH=0
#            (the second write reuses the SAME page's slot 1 -- util.c:1740:
#             "This device grants one successful mcast route per boot, so the
#              second shot of a two-write sequence must reuse this page -- hence a
#              byte-identical duplicate of the lock/waiter/task triple at a
#              different offset."  LOCK2_OFF/W02_OFF exist for exactly this.)
#
# FALSIFIABLE PREDICTION, written before the run:
#   If the AFU blocker is the fresh-page turnover (a second reclaim under
#   pressure), arm `slot1` needs NO new reclaim, so its own log must show
#   "second shot (slot1/realcred) routed=1" and -- the prize -- the first
#   `doors open` at AFU.  If slot1 also fails, the blocker is not the turnover
#   but whatever the page's slot 1 itself needs, and the next single variable is
#   the page/slot geometry (LOCK2_OFF) or the cred-pair closure.
#   A `fresh` sample is kept so the two arms are measured in one session.
#
# Safety: /data only, never a partition, never persist.
# =============================================================================
set -u
ARM="${1:?usage: afu-shot.sh fresh|slot1}"
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
BIN="${BIN:-gl223}"
LOG=/data/local/tmp/gl.out
NATIVE=/data/local/tmp/.ghostlock_native.log
WAIT="${WAIT:-420}"
OUT="afu-$(date '+%m%d_%H%M%S')-$ARM"
mkdir -p "$OUT"

case "$ARM" in
  fresh) KV="GHOSTLOCK_W2_SECOND=;GHOSTLOCK_W2_SECOND_FRESH=1" ;;
  slot1) KV="GHOSTLOCK_W2_SECOND=realcred;GHOSTLOCK_W2_SECOND_FRESH=0" ;;
  *) echo "[fatal] unknown arm '$ARM'"; exit 2 ;;
esac

sh_() { timeout 30 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb $SERIAL get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
is_bootid() { echo "$1" | grep -qE '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'; }

push_recipe() {
  for a in 1 2 3; do
    sh_ "rm -f /data/local/tmp/recipe.env" >/dev/null 2>&1
    out="$(timeout 90 adb $SERIAL push "$R_HOST" /data/local/tmp/recipe.env 2>&1 | tr -d "\r")"
    printf '%s' "$out" | grep -q "1 file pushed" && { echo "[push] ok (try $a)"; return 0; }
    echo "[push] try $a failed: $out"; sleep 2
  done
  return 1
}

# ---- device + AFU ---------------------------------------------------------
for i in $(seq 1 40); do
  online && [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && break
  sleep 5
done
PIN="${UNLOCK_PIN:-}"
st=""
for i in $(seq 1 30); do
  st="$(sh_ "dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1")"
  [ "$st" = "RUNNING_UNLOCKED" ] && break
  if [ -n "$PIN" ]; then
    sh_ 'input keyevent 224' >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 82'  >/dev/null 2>&1; sleep 1
    sh_ 'wm dismiss-keyguard' >/dev/null 2>&1
    sh_ "input text $PIN"    >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 66'  >/dev/null 2>&1
  fi
  sleep 5
done
if [ "$st" != "RUNNING_UNLOCKED" ]; then
  echo "REFUSING: not AFU (state='$st') -- the delivery premise is Shizuku AND AFU"; exit 7
fi
echo "[regime] $st  procs=$(sh_ 'ls -d /proc/[0-9]* 2>/dev/null | wc -l')  $(sh_ 'grep -m1 ^MemFree /proc/meminfo')"

# ---- recipe + arm verification on the DEVICE -----------------------------
PUSH_ROOT="$(printf '%s' "$PWD" | sed 's|^/\([a-zA-Z]\)/|\U\1:/|')"
R_HOST="$PUSH_ROOT/$OUT/recipe.env"
cp recipe/dace-5.15.144.env "$R_HOST"
for kv in "GHOSTLOCK_PAIRS=48" "GHOSTLOCK_PRESTEAL=2" "GHOSTLOCK_PRESTEAL_PAIRS=40" \
          "GHOSTLOCK_KEEP_PERMISSIVE=1" ${KV//;/ }; do
  k="${kv%%=*}"
  if grep -qE "^${k}=" "$R_HOST"; then sed -i "s|^${k}=.*|${kv}|" "$R_HOST"; else printf '%s\n' "$kv" >> "$R_HOST"; fi
done
push_recipe || { echo "[fatal] recipe push failed"; exit 6; }
dev_sec="$(sh_ "sed -n 's/^GHOSTLOCK_W2_SECOND=//p' /data/local/tmp/recipe.env | head -1")"
dev_fresh="$(sh_ "sed -n 's/^GHOSTLOCK_W2_SECOND_FRESH=//p' /data/local/tmp/recipe.env | head -1")"
want_sec="$(printf '%s' "$KV" | tr ';' '\n' | sed -n 's/^GHOSTLOCK_W2_SECOND=//p' | head -1)"
want_fresh="$(printf '%s' "$KV" | tr ';' '\n' | sed -n 's/^GHOSTLOCK_W2_SECOND_FRESH=//p' | head -1)"
echo "[recipe] dev_second='$dev_sec' want='$want_sec' | dev_fresh='$dev_fresh' want='$want_fresh'"
if [ "$dev_sec" != "$want_sec" ] || [ "$dev_fresh" != "$want_fresh" ]; then
  echo "[fatal] arm not in force on the device (arm=$ARM) -- refusing to measure"; exit 6
fi

# ---- stray cleanup -------------------------------------------------------
n="$(sh_ "ps -A -o NAME 2>/dev/null | grep -c '^$BIN\$'")"
if [ "${n:-0}" != "0" ]; then
  echo "[clean] $n stray $BIN"; sh_ "pkill -9 $BIN" >/dev/null 2>&1; sleep 3
  n="$(sh_ "ps -A -o NAME 2>/dev/null | grep -c '^$BIN\$'")"
  if [ "${n:-0}" != "0" ]; then echo "[clean] still $n -- rebooting for a known start"; adb $SERIAL reboot >/dev/null 2>&1; for i in $(seq 1 40); do online && break; sleep 5; done; sleep 15; fi
fi

# ---- launch --------------------------------------------------------------
sh_ "rm -f $LOG" >/dev/null 2>&1
bi0="$(sh_ 'cat /proc/sys/kernel/random/boot_id')"
is_bootid "$bi0" || { echo "[fatal] boot_id unreadable"; exit 4; }
sh_ "cd /data/local/tmp && setsid ./run.sh $BIN >/dev/null 2>&1 & sleep 2; true" >/dev/null
echo "[launch] $(date '+%H:%M:%S') boot=${bi0:0:8}  arm=$ARM  (wait<=${WAIT}s)"

res="timeout"; t=0
while [ "$t" -lt "$WAIT" ]; do
  sleep 15; t=$((t + 15))
  snap="$(sh_ "echo bi=\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null); echo doors=\$(grep -c 'doors open' < $LOG 2>/dev/null); echo alive=\$(ps -A -o NAME 2>/dev/null | grep -c '^$BIN\$'); echo done=\$(grep -c 'doors open\|failed after\|ORACLE child exit' < $LOG 2>/dev/null)")"
  gv() { printf '%s\n' "$snap" | grep -m1 "^$1=" | cut -d= -f2- | tr -d ' \r'; }
  bi="$(gv bi)"; doors="$(gv doors)"; alive="$(gv alive)"
  if ! is_bootid "$bi"; then res="PANIC(offline)"; break; fi
  [ "$bi" != "$bi0" ] && { res="PANIC(reboot)"; break; }
  case "$doors" in ''|*[!0-9]*) ;; 0) ;; *) res="DOORS-OPEN"; break ;; esac
  case "$alive" in ''|*[!0-9]*) ;; 0) res="exited"; break ;; esac
done

# ---- archive -------------------------------------------------------------
for i in $(seq 1 30); do online && break; sleep 5; done
sleep 3
log_ok=0
for i in $(seq 1 6); do
  for j in $(seq 1 20); do online && break; sleep 3; done
  sh_ "cat $LOG" > "$OUT/gl.log" 2>/dev/null
  sz=$(wc -c < "$OUT/gl.log" 2>/dev/null || echo 0)
  [ "${sz:-0}" -ge 400 ] && { log_ok=1; break; }
  echo "[archive] log read try $i gave ${sz:-0} bytes; retrying"; sleep 5
done
[ "$log_ok" = 0 ] && echo "[archive] WARNING: log unreadable -- verdict below is NOT usable"
timeout 30 adb $SERIAL shell "cat $NATIVE" > "$OUT/native.log" 2>/dev/null
timeout 30 adb $SERIAL shell "cat /sys/fs/pstore/dmesg-ramoops-0" > "$OUT/ramoops.txt" 2>/dev/null

# ---- verdict, from THIS attempt's own log --------------------------------
G() { grep -ac "$1" "$OUT/gl.log" 2>/dev/null || echo 0; }
pc=$(python crash-parse.py "$OUT" 2>/dev/null | sed -n 's/.*fatal pc = \(.*\)   .*/\1/p' | tail -1)
[ -z "${pc:-}" ] && pc="$(grep -ahoE 'rt_mutex_adjust_prio_chain\+0x[0-9a-f]+' "$OUT/ramoops.txt" 2>/dev/null | tail -1)"
echo "[verdict] arm=$ARM result=$res log_ok=$log_ok" \
     "walk_won=$(G 'mcast route won') write_landed=$(G 'write LANDED')" \
     "$(grep -ahoE 'second shot \([^)]*\) routed=[0-9]+ \(verified=[0-9]+\)' "$OUT/gl.log" 2>/dev/null | tail -1)" \
     "$(grep -ahoE 'beacon lead_uid=[0-9]+[^ ]*.*' "$OUT/gl.log" 2>/dev/null | tail -1)" \
     "hits=$(G '\-> HIT') miss=$(G 'MISS(')" "${pc:+pc=$pc}"
echo "[out] $OUT"
