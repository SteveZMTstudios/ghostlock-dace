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
  sc0)   KV="GHOSTLOCK_W2_SECOND=;GHOSTLOCK_W2_SECOND_FRESH=0" ;;
  *) echo "[fatal] unknown arm '$ARM'"; exit 2 ;;
esac
# EXTRA_KV: semicolon-separated extra recipe keys on TOP of the arm, so one more
# variable can be measured without inventing another arm name.
EXTRA_KV="${EXTRA_KV:-}"
[ -n "$EXTRA_KV" ] && KV="$KV;$EXTRA_KV"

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
# THE AFU CRITERION, and it must land IN THE ARCHIVE.
#
# Steve asked the question this file was failing: "after a reboot you have to type the
# PIN -- did every round, and every post-crash round, actually enter it, and were they
# all RUNNING_UNLOCKED?"  Audited 2026-10-08 14:2x: `regime_in_archive=none` for ALL 17
# run directories.  The driver printed "[regime] RUNNING_UNLOCKED" to stdout and threw it
# away, so every "this run was AFU" claim in my own tables was unauditable -- and the
# payload's own `ce=` label is a constant recipe string (ce=locked in every run,
# including the successes), so it proves nothing.
#
# So the gate now (a) uses `Unlock time:` -- the field that actually tracks CE being
# unlocked this boot -- as the criterion, (b) keeps `State:` only as corroboration, and
# (c) WRITES the evidence into regime.txt inside the run directory before anything else.
# `State: RUNNING_UNLOCKED` alone is a derived field; `Unlock time: <unknown>` is what
# distinguishes "never unlocked since boot" (BFU) from AFU.
afu_probe() {
  sh_ "echo -n 'unlock_time='; dumpsys user 2>/dev/null | grep -m1 'Unlock time' | sed 's/^ *//'; \
       echo -n 'state='; dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1; \
       echo -n 'memfree='; grep -m1 ^MemFree /proc/meminfo | awk '{print \$2}'; \
       echo -n 'procs='; ls -d /proc/[0-9]* 2>/dev/null | wc -l; \
       echo -n 'boot_id='; cat /proc/sys/kernel/random/boot_id; \
       echo -n 'uptime='; cut -d' ' -f1 /proc/uptime; \
       echo -n 'enforce='; cat /sys/fs/selinux/enforce; \
       echo -n 'checkreqprot='; cat /sys/fs/selinux/checkreqprot"
}
is_afu() { printf '%s\n' "$1" | grep -q 'unlock_time=.*[0-9]'; }
st="$(afu_probe)"
echo "[before] $(printf '%s' "$st" | tr '\n' ' ')"
for i in $(seq 1 24); do
  is_afu "$st" && break
  if [ -n "$PIN" ]; then
    sh_ 'input keyevent 224' >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 82'  >/dev/null 2>&1; sleep 1
    sh_ 'wm dismiss-keyguard' >/dev/null 2>&1; sleep 1
    sh_ "input text $PIN"    >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 66'  >/dev/null 2>&1
  fi
  sleep 4
  st="$(afu_probe)"
done
printf '%s\n' "$st" > "$OUT/regime.txt"
echo "[after ] $(printf '%s' "$st" | tr '\n' ' ')"
echo "[regime] $(printf '%s' "$st" | tr '\n' ' ')  >> $OUT/regime.txt"
if ! is_afu "$st"; then
  echo "REFUSING: not AFU (unlock_time is <unknown> => CE never unlocked this boot)."
  echo "          The delivery premise is Shizuku AND AFU; a BFU run answers a different"
  echo "          question, and 'unlock_time' is the only field that settles it."
  exit 7
fi

# ---- recipe + arm verification on the DEVICE -----------------------------
#
# THE RECIPE IS THE SINGLE SOURCE OF TRUTH.  This driver used to carry a
# hard-coded override list -- GHOSTLOCK_PAIRS=48, GHOSTLOCK_PRESTEAL=2,
# GHOSTLOCK_PRESTEAL_PAIRS=40, GHOSTLOCK_KEEP_PERMISSIVE=1 -- and applied it ON
# TOP of the recipe.  Audited 2026-10-08 14:50: the recipe says PRESTEAL=0 (the
# free-path configuration this project measured at 11.2 MB), so that list
# SILENTLY REPLACED the delivery configuration with PRESTEAL=2 in every run that
# did not happen to also pass EXTRA_KV="...GHOSTLOCK_PRESTEAL=0".
#
# Consequence, and it invalidated a claim I had written down: the run that
# "repeated" the delivery config (afu-1008_140213) and all three CERTIFIED
# samples (142559 / 142923 / 143157) actually ran PRESTEAL=2 (with FLUSH=0 from
# the recipe) -- a THIRD configuration.  So "the delivery config lost a clean
# repeat" was never measured; what was measured is that this hybrid loses.
#
# This is the same defect class as the hard-coded GHOSTLOCK_PAIRS=48 that killed
# the 2026-10-07 PRESTEAL=0 arm in presteal-sweep.sh.  The fix is the same: the
# only keys this harness may WRITE are the ones an arm asks for (arm KV +
# EXTRA_KV).  Everything the harness merely NEEDS is VERIFIED, and a missing key
# is reported instead of being patched over -- a harness that edits the thing it
# is measuring is not measuring it.
PUSH_ROOT="$(printf '%s' "$PWD" | sed 's|^/\([a-zA-Z]\)/|\U\1:/|')"
R_HOST="$PUSH_ROOT/$OUT/recipe.env"
cp recipe/dace-5.15.144.env "$R_HOST"
for kv in ${KV//;/ }; do
  [ -z "$kv" ] && continue
  k="${kv%%=*}"
  if grep -qE "^${k}=" "$R_HOST"; then sed -i "s|^${k}=.*|${kv}|" "$R_HOST"; else printf '%s\n' "$kv" >> "$R_HOST"; fi
done
push_recipe || { echo "[fatal] recipe push failed"; exit 6; }
# ARM VERIFICATION, generically and ON THE DEVICE: every key in $KV must read back
# with the same value.  Two A/Bs already ran the wrong arm twice (2026-10-08 12:06,
# and a hard-coded GHOSTLOCK_PAIRS=48 in presteal-sweep.sh defeated a whole arm),
# so this is now the only accepted proof that the intended configuration is in force.
bad=0
while IFS= read -r kv; do
  [ -z "$kv" ] && continue
  k="${kv%%=*}"; w="${kv#*=}"
  devv="$(sh_ "sed -n 's/^${k}=//p' /data/local/tmp/recipe.env | head -1")"
  printf '[recipe] %-32s dev=%s want=%s\n' "$k" "${devv:-<unset>}" "$w"
  [ "$devv" != "$w" ] && bad=1
done < <(printf '%s' "$KV" | tr ';' '\n')
[ "$bad" = 1 ] && { echo "[fatal] an arm key is not in force on the device (arm=$ARM) -- refusing to measure"; exit 6; }
# The keys the harness depends on are now only CHECKED (never written), and the
# values actually in force are printed so an archive carries its own config.
echo "[config] keys this verdict depends on:"
for k in GHOSTLOCK_PRESTEAL GHOSTLOCK_FLUSH GHOSTLOCK_PAIRS GHOSTLOCK_W2_SECOND \
         GHOSTLOCK_W2_SECOND_FRESH GHOSTLOCK_KEEP_PERMISSIVE GHOSTLOCK_UID_BEACON; do
  printf '[config]   %-30s = %s\n' "$k" "$(sh_ "sed -n 's/^${k}=//p' /data/local/tmp/recipe.env | head -1")"
done

# ---- stray cleanup -------------------------------------------------------
# A LIVE payload poisons the per-cpu order-2 pools, so an attempt on top of one is
# not a clean measurement.  But measured 2026-10-08 13:20: this guard used to
# `adb reboot` when pkill could not take the stray -- and the stray it could not
# take was ROOT-OWNED, i.e. THE ROOT CHANNEL HOLDER FROM THE ATTEMPT THAT HAD JUST
# SUCCEEDED.  So the guard destroyed the very thing the run had produced: the
# reboot changed boot_id, the payload's `su` died with the old boot, and the device
# came back rootless.  Steve watched it happen and said so.
#
# Rule now: a ROOT-OWNED stray is a RESULT, never garbage.  Report it, keep it, and
# refuse to measure on top of it (the machine is not in a known start state) --
# refusing costs one measurement, rebooting costs the delivery.  Escape hatches are
# explicit: FORCE=1 measures anyway, ALLOW_REBOOT=1 permits the old behaviour.
stray_info="$(sh_ "ps -A -o NAME,USER 2>/dev/null | awk '\$1==\"$BIN\"{print \$2}'")"
n_stray="$(printf '%s\n' "$stray_info" | grep -c .)"
n_root="$(printf '%s\n' "$stray_info" | grep -c '^root$')"
if [ "${n_stray:-0}" != "0" ]; then
  echo "[stray] $n_stray live '$BIN' ($n_root root-owned): $(printf '%s' "$stray_info" | tr '\n' ' ')"
  if [ "${n_root:-0}" != "0" ]; then
    if [ "${FORCE:-0}" != "1" ]; then
      echo "[keep] root-owned '$BIN' is the ROOT CHANNEL HOLDER from a successful attempt."
      echo "[keep] refusing to reboot (that destroyed the channel on 2026-10-08) and"
      echo "[keep] refusing to measure on top of it.  FORCE=1 to measure anyway."
      exit 8
    fi
    echo "[keep] FORCE=1 -- measuring on top of a live root channel holder"
  else
    sh_ "pkill -9 $BIN" >/dev/null 2>&1; sleep 3
    n2="$(sh_ "ps -A -o NAME 2>/dev/null | grep -c '^$BIN\$'")"
    if [ "${n2:-0}" != "0" ]; then
      if [ "${ALLOW_REBOOT:-0}" = "1" ]; then
        echo "[clean] pkill did not take $n2 non-root stray(s); ALLOW_REBOOT=1 -- rebooting"
        adb $SERIAL reboot >/dev/null 2>&1
        for i in $(seq 1 40); do online && break; sleep 5; done; sleep 15
      else
        echo "[clean] pkill did not take $n2 non-root stray(s); refusing (ALLOW_REBOOT=1 to reboot)"; exit 8
      fi
    fi
  fi
fi

# ---- launch --------------------------------------------------------------
sh_ "rm -f $LOG" >/dev/null 2>&1
bi0="$(sh_ 'cat /proc/sys/kernel/random/boot_id')"
is_bootid "$bi0" || { echo "[fatal] boot_id unreadable"; exit 4; }
# KILL_ALL=1: drop background apps BEFORE the settle window.  Rationale (ultragoal
# 2026-10-06 table): "adb + am kill-all" doubled the W2->W2b progress (2/6 vs 1/10)
# on this payload -- a freed-memory machine runs less direct reclaim, i.e. fewer
# order-2 interlopers in the free->alloc window.  A/B knob, off by default.
if [ "${KILL_ALL:-0}" = "1" ]; then
  echo "[killall] $(date '+%H:%M:%S') am kill-all before settle"
  sh_ 'am kill-all' >/dev/null 2>&1
  sleep 5
fi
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

# The REGIME CRITERION HAS TO COME FROM THE PAYLOAD'S OWN STATE LINE, not from
# `dumpsys user`.  Measured 2026-10-08 13:15: the driver passed its RUNNING_UNLOCKED
# gate, launched, and minutes later `dumpsys user` reported RUNNING_LOCKED with
# `Unlock time: <unknown>` -- while the PREVIOUS attempt's own state line said
# `ce=locked procs=429 memfree=13924 kB`, i.e. AFU-like load.  `Unlock time` is
# per-boot and `Last logged in` is PERSISTED across boots, so those fields cannot
# be read as "this attempt was AFU".  procs/memfree are what the exploit actually
# ran against, so they are the honest regime record: BFU ~= 195 MB / ~369 procs,
# AFU ~= 12-31 MB / 420-530 procs.
mstate="$(grep -ah -m1 'state pid=' "$OUT/gl.log" 2>/dev/null)"
mprocs="$(printf '%s' "$mstate" | grep -oE 'procs=[0-9]+' | cut -d= -f2)"
mmemfree="$(printf '%s' "$mstate" | grep -oE 'memfree=[0-9]+ kB' | cut -d= -f2- | tr -d 'kB ')"
# "REBOOT NOW" with NO Oops is the payload's own voluntary restore request (its
# permissive restore needs checkreqprot==0 as well as enforce==0), not a panic.
reboot_req=$(G 'REBOOT NOW')
oops=$(G 'Unable to handle')
[ "$res" = "PANIC(reboot)" ] && [ "$reboot_req" != "0" ] && [ "$oops" = "0" ] && res="REBOOT(voluntary)"

echo "[verdict] arm=$ARM result=$res log_ok=$log_ok regime_procs=${mprocs:-?} regime_memfree=${mmemfree:-?}kB" \
     "walk_won=$(G 'mcast route won') write_landed=$(G 'write LANDED') doors=$(G 'doors open')" \
     "$(grep -ahoE 'second shot \([^)]*\) routed=[0-9]+ \(verified=[0-9]+\)' "$OUT/gl.log" 2>/dev/null | tail -1)" \
     "$(grep -ahoE 'beacon lead_uid=[0-9]+[^ ]*.*' "$OUT/gl.log" 2>/dev/null | tail -1)" \
     "hits=$(G '\-> HIT') miss=$(G 'MISS(')" "${pc:+pc=$pc}"
echo "[out] $OUT"
