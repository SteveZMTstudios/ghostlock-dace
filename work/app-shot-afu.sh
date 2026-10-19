#!/usr/bin/env bash
# =============================================================================
# app-shot-afu.sh <def|notrim|trim> -- ONE bounded attempt of the DELIVERY route
# at AFU:
#
#     app (untrusted_app) --Shizuku binder--> ShizukuUserService (uid 2000,
#     u:r:shell:s0) --exec--> libghostlock64.so
#
# WHY A SECOND DRIVER.  afu-shot.sh fires `/data/local/tmp/run.sh $BIN` over
# `adb shell`, which is the SAME uid/domain but NOT the delivery chain: it never
# goes through ShizukuUserService, so it cannot see GHOSTLOCK_UITRIM, and it
# feeds /data/local/tmp/recipe.env instead of the app's own asset.
#
# *** THE STICKY OVERRIDE (found 2026-10-08 21:33, and it invalidated the run
# *** that found it).  `runner_env` is NOT a per-run extra: RunActivity.kt:112
# *** does `getStringExtra("runner_env")?.let { Jailbreak.setRunnerEnvOverrides
# *** (this, it) }`, which writes the string into SharedPreferences
# *** (Jailbreak.kt:269).  runnerEnvOverrides() is a FULL REPLACEMENT of that
# *** string (split on ';'), so a run that does NOT pass the extra inherits the
# *** previous run's override forever.  Evidence: the first shot of this driver
# *** defaulted to "no override" and the app logged
# ***     trim: DISABLED (GHOSTLOCK_UITRIM=0)
# *** -- i.e. it ran the *other* arm.  This exact trap is already documented in
# *** shizuku-freshboot2.sh ("a single earlier --es runner_env GHOSTLOCK_ROUTE=tcp
# *** silently reconfigured ...") and shizuku-hunt.sh:155 ("runner_env is a FULL
# *** REPLACEMENT of the app's sticky override string").
# *** So this driver ALWAYS passes --es runner_env, explicitly '' for the true
# *** default (empty string -> runnerEnvOverrides() returns emptyMap -> the app's
# *** asset recipe is the whole configuration), and it READS BACK the arm the app
# *** actually chose (the `trim:` line) instead of trusting the command line.
#
# ARMS -- the requested arm and what the app must then log:
#   def     runner_env ''                  -> app logs "trim: am kill-all"
#   notrim  runner_env GHOSTLOCK_UITRIM=0   -> app logs "trim: DISABLED"
#   trim    runner_env GHOSTLOCK_UITRIM=1   -> app logs "trim: am kill-all"
# (def and trim should be identical; notrim is the un-A/B'd variable.)
#
# PRE-REGISTERED CRITERION (written before the runs):
#   If the pre-exec `am kill-all` -- which rewrites the pcp/free ordering that
#   the delivery config (FLUSH=0 + PRESTEAL=0) depends on -- is what makes the
#   delivery route miss its reclaim, `notrim` must reach `doors open` and `def`
#   must not.  If both look the same, the trim is not the lever.
#
# NOTHING ELSE IS WRITTEN.  This driver never writes a recipe key, never
# reboots (a root-owned stray is a RESULT -- see afu-shot.sh), and gates on
# `Unlock time:` BEFORE anything touches the exploit, with the evidence landing
# in regime.txt inside the run directory.
# Safety: /data only, never a partition, never persist.
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG=io.github.ghostlock.dace
NATIVE=/data/local/tmp/.ghostlock_native.log
WAIT="${WAIT:-240}"
PIN="${UNLOCK_PIN:-${PIN:-}}"

ARM="${1:-def}"
case "$ARM" in
  def)    REV=""                ; want_trim=ON  ;;
  notrim) REV="GHOSTLOCK_UITRIM=0"; want_trim=OFF ;;
  trim)   REV="GHOSTLOCK_UITRIM=1"; want_trim=ON  ;;
  # ---- round157 arms (2026-10-12) ------------------------------------------
  # The app's derived env already pins the four round-157 switches and
  # MAX_ATTEMPTS=1 (Jailbreak.runnerEnv).  What it does NOT match is
  # GHOSTLOCK_FLUSH: the app forces 1 (tuned for BFU) while the validated shell
  # recipe pins 0, and the app route's first AFU shot showed exactly the W1
  # miss that FLUSH is about (`route won ... enforce=1 at every ckpt ->
  # "Write 1 failed"`).  `f0` is that single-variable A/B.
  # NOTE: overrides now WIN over the app's derived keys (Jailbreak.runnerEnv
  # returns recipe + derived + overrides), which is what makes this reachable.
  f0)     REV="GHOSTLOCK_FLUSH=0" ; want_trim=ON  ;;
  r157)   REV="GHOSTLOCK_LOCK_MM=1;GHOSTLOCK_WITNESS_GATE=0;GHOSTLOCK_SKIP_W2B=1;GHOSTLOCK_SKIP_FINAL_EXEC=1"; want_trim=ON ;;
  *) echo "[fatal] unknown arm '$ARM' (def|notrim|trim|f0|r157)"; exit 2 ;;
esac
OUT="appshot-$ARM-$(date '+%m%d_%H%M%S')"
mkdir -p "$OUT"

sh_() { timeout 30 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb $SERIAL get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
is_bootid() { echo "$1" | grep -qE '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'; }
G() { local n; n=$(grep -ac -- "$1" "$OUT/native.log" 2>/dev/null); printf '%s' "${n:-0}"; }

echo "=============== PRE (arm=$ARM want_trim=$want_trim) ==============="
for i in $(seq 1 40); do
  online && [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && break
  sleep 5
done
online || { echo "[fatal] device never came online"; exit 3; }

# ---- AFU gate, evidence INTO the archive -------------------------------------
afu_probe() {
  sh_ "echo -n 'unlock_time='; dumpsys user 2>/dev/null | grep -m1 'Unlock time' | sed 's/^ *//'; \
       echo -n 'state='; dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1; \
       echo -n 'memfree='; grep -m1 ^MemFree /proc/meminfo | awk '{print \$2}'; \
       echo -n 'procs='; ls -d /proc/[0-9]* 2>/dev/null | wc -l; \
       echo -n 'boot_id='; cat /proc/sys/kernel/random/boot_id; \
       echo -n 'uptime='; cut -d' ' -f1 /proc/uptime; \
       echo -n 'enforce='; cat /sys/fs/selinux/enforce; \
       echo -n 'checkreqprot='; cat /sys/fs/selinux/checkreqprot; \
       echo -n 'flash_locked='; getprop ro.boot.flash.locked; \
       echo -n 'vbstate='; getprop ro.boot.verifiedbootstate"
}
is_afu() { printf '%s\n' "$1" | grep -q 'unlock_time=.*[0-9]'; }
st="$(afu_probe)"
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
if ! is_afu "$st"; then
  echo "REFUSING: not AFU (unlock_time is <unknown> => CE never unlocked this boot)."
  exit 7
fi

# ---- what configuration will the app actually run? ---------------------------
echo "[asset] comparing the INSTALLED apk's asset against the canonical recipe"
APK="$(sh_ "pm path $PKG" | sed -n 's/^package://p' | head -1)"
W="$(cygpath -w "$PWD/$OUT/base.apk" 2>/dev/null || printf '%s' "$PWD/$OUT/base.apk")"
asset_ok=0
if timeout 120 adb $SERIAL pull "$APK" "$W" >/dev/null 2>&1; then
  unzip -p "$OUT/base.apk" "assets/ghostlock/recipe.env" 2>/dev/null > "$OUT/asset-recipe.env"
  diff <(grep -vE '^[[:space:]]*#|^[[:space:]]*$' recipe/dace-5.15.144.env | sort) \
       <(grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$OUT/asset-recipe.env" 2>/dev/null | sort) > "$OUT/asset-diff.txt" 2>&1
  if [ -s "$OUT/asset-diff.txt" ]; then
    echo "[asset] !! INSTALLED ASSET DIFFERS FROM CANONICAL -- this run is NOT the delivery config:"
    sed 's/^/  /' "$OUT/asset-diff.txt"
  else
    echo "[asset] asset == canonical recipe (the delivery config is what will run)"; asset_ok=1
  fi
  rm -f "$OUT/base.apk"
else
  echo "[asset] WARNING: could not pull the apk -- configuration NOT verified for this run"
fi

# ---- transport preconditions ------------------------------------------------
su_user="$(sh_ "ps -A -o NAME,USER 2>/dev/null | awk '\$1==\"shizuku_server\"{print \$2}' | head -1")"
if [ "$su_user" != "shell" ]; then
  echo "[shizuku] server not up (user='${su_user:-none}') -- starting it via the starter"
  bash shizuku-start.sh >/dev/null 2>&1 || true
  su_user="$(sh_ "ps -A -o NAME,USER 2>/dev/null | awk '\$1==\"shizuku_server\"{print \$2}' | head -1")"
fi
echo "[shizuku] shizuku_server user=${su_user:-none}  (want: shell)"
[ "$su_user" = "shell" ] || { echo "[fatal] no uid-2000 shizuku_server; the app's Shizuku route cannot bind"; exit 5; }
g="$(sh_ "dumpsys package $PKG 2>/dev/null | grep -m1 'manager.permission.API_V23:'")"
echo "[shizuku] perm: ${g:-<none>}"
printf '%s\n' "$g" | grep -q 'granted=true' || sh_ "pm grant $PKG moe.shizuku.manager.permission.API_V23" >/dev/null 2>&1

# ---- arm record -------------------------------------------------------------
{ echo "arm=$ARM"; echo "want_trim=$want_trim"; echo "runner_env_arg=<${REV}>"
  echo "asset_ok=$asset_ok"; echo "shizuku_user=$su_user"; } >> "$OUT/regime.txt"
echo "[arm] requested=$ARM (runner_env='$REV')  out=$OUT"

# ---- archive the PREVIOUS log, then clear -----------------------------------
sh_ "cat $NATIVE 2>/dev/null" > "$OUT/prev_native.log" 2>/dev/null
sh_ "rm -f $NATIVE" >/dev/null 2>&1

# ---- fire ------------------------------------------------------------------
HOST_LC="$OUT/logcat.txt"
( timeout $((WAIT + 60)) adb $SERIAL logcat -v time \
    -s GhostLock:V GhostLockSvc:V Shizuku:V ShizukuService:V ShizukuProvider:V Service:V \
    > "$HOST_LC" 2>&1 & )
sleep 1
bi0="$(sh_ 'cat /proc/sys/kernel/random/boot_id')"
is_bootid "$bi0" || { echo "[fatal] boot_id unreadable"; exit 4; }

# ALWAYS pass runner_env.  `''` is the true default (empty string clears the
# sticky override); the literal quotes are required or `am` sees `--es` with no
# value and errors.
if [ -n "$REV" ]; then REV_Q="'$REV'"; else REV_Q="''"; fi
extra="--es route shizuku --es runner_env $REV_Q"
# Warm up first: the server pushes the binder on a foreground transition, and if
# that happens before our ShizukuProvider exists the push is lost ("provider is
# null <pkg>.shizuku", no retry).  RunActivity, not MainActivity: MainActivity
# runs a continuous logcat pump that rotates the device buffer.
sh_ "am force-stop $PKG" >/dev/null
sh_ "am start -n $PKG/.RunActivity" >/dev/null
sleep 6
echo "[launch] $(date '+%H:%M:%S') boot=${bi0:0:8}  ($extra)  wait<=${WAIT}s"
sh_ "am start -n $PKG/.RunActivity --ez autorun true $extra" | head -2

res="timeout"; t=0
while [ "$t" -lt "$WAIT" ]; do
  sleep 15; t=$((t + 15))
  snap="$(sh_ "echo bi=\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null); \
               echo doors=\$(grep -c 'doors open' $NATIVE 2>/dev/null); \
               echo fin=\$(grep -cE 'exploit complete|failed after|ORACLE child exit|gave up' $NATIVE 2>/dev/null); \
               echo app=\$(ps -A -o NAME 2>/dev/null | grep -c '^io.github.ghostlock.dace\$')")"
  gv() { printf '%s\n' "$snap" | grep -m1 "^$1=" | cut -d= -f2- | tr -d ' \r'; }
  bi="$(gv bi)"; doors="$(gv doors)"; fin="$(gv fin)"
  echo "  [t=${t}s] bi=${bi:0:8} doors=$doors fin=$fin"
  if ! is_bootid "$bi"; then res="PANIC(offline)"; break; fi
  [ "$bi" != "$bi0" ] && { res="PANIC(reboot)"; break; }
  case "$doors" in ''|*[!0-9]*) ;; 0) ;; *) res="DOORS-OPEN"; break ;; esac
  case "$fin"   in ''|*[!0-9]*) ;; 0) ;; *) res="finished(no doors)"; break ;; esac
done
if [ "$t" -ge "$WAIT" ]; then
  a="$(sh_ "ps -A -o NAME 2>/dev/null | grep -c '^io.github.ghostlock.dace\$'")"
  [ "${a:-1}" = "0" ] && res="app-exited(no doors)"
fi
echo "[verdict] $res  (t=${t}s)"

# ---- archive ----------------------------------------------------------------
for i in $(seq 1 30); do online && break; sleep 5; done
sleep 3
log_ok=0
for i in $(seq 1 6); do
  for j in $(seq 1 20); do online && break; sleep 3; done
  sh_ "cat $NATIVE" > "$OUT/native.log" 2>/dev/null
  sz=$(wc -c < "$OUT/native.log" 2>/dev/null || echo 0)
  [ "${sz:-0}" -ge 400 ] && { log_ok=1; break; }
  echo "[archive] log read try $i gave ${sz:-0} bytes; retrying"; sleep 5
done
[ "$log_ok" = 0 ] && echo "[archive] WARNING: log unreadable -- verdict below is NOT usable"
timeout 30 adb $SERIAL shell "cat /sys/fs/pstore/dmesg-ramoops-0" > "$OUT/ramoops.txt" 2>/dev/null

# ---- ARM ACTUALLY IN FORCE, read back from the app's own log ----------------
arm_obs="?"
if grep -qa 'trim: DISABLED' "$OUT/logcat.txt" 2>/dev/null; then arm_obs="OFF"; fi
if grep -qa 'trim: am kill-all' "$OUT/logcat.txt" 2>/dev/null; then arm_obs="ON"; fi
arm_match=0
[ "$arm_obs" = "$want_trim" ] && arm_match=1
echo "[arm-observed] trim=$arm_obs  want=$want_trim  match=$arm_match  (from the app's own log)"
{ echo "trim_observed=$arm_obs"; echo "trim_match=$arm_match"; } >> "$OUT/regime.txt"
if [ "$arm_match" != 1 ] && [ "$arm_obs" != "?" ]; then
  echo "[arm-observed] !! THE APP RAN A DIFFERENT ARM THAN REQUESTED -- this sample is NOT usable as arm=$ARM"
fi

# ---- verdict, from THIS attempt's own log -----------------------------------
mstate="$(grep -ah -m1 'state pid=' "$OUT/native.log" 2>/dev/null)"
mprocs="$(printf '%s' "$mstate" | grep -oE 'procs=[0-9]+' | cut -d= -f2)"
mmemfree="$(printf '%s' "$mstate" | grep -oE 'memfree=[0-9]+ kB' | cut -d= -f2- | tr -d 'kB ')"
echo "[verdict] arm=$ARM trim_obs=$arm_obs match=$arm_match result=$res log_ok=$log_ok" \
     "regime_procs=${mprocs:-?} regime_memfree=${mmemfree:-?}kB" \
     "walk_won=$(G 'mcast route won') write_landed=$(G 'write LANDED')" \
     "$(grep -ahoE 'second shot \([^)]*\) routed=[0-9]+ \(verified=[0-9]+\)' "$OUT/native.log" 2>/dev/null | tail -1)" \
     "hits=$(G '\-> HIT') miss=$(G 'MISS(')"
pc="$(grep -ahoE 'rt_mutex_adjust_prio_chain\+0x[0-9a-f]+' "$OUT/ramoops.txt" 2>/dev/null | tail -1)"
[ -n "${pc:-}" ] && echo "[verdict] pc=$pc"

# ---- the four hard criteria, only when it claims root -----------------------
if [ "$res" = "DOORS-OPEN" ]; then
  echo "--- THE FOUR HARD CRITERIA (read from the device now) ---"
  { echo "### uid 2000 asks su:"
    sh_ "id; /data/local/tmp/su -c 'id' 2>&1 || echo '(su failed)'"
    echo "### file channel:"
    sh_ 'for f in /data/local/tmp/.glstate /data/local/tmp/.glout /data/local/tmp/.gllive; do echo -n "$f = "; cat "$f" 2>/dev/null | head -2; echo; done'
    echo "### root domain can execute:"
    sh_ "/data/local/tmp/su -c 'cat /proc/sys/kernel/random/boot_id; head -2 /proc/self/status' 2>&1 | head -4"
    echo "### device health:"
    sh_ "getprop ro.boot.flash.locked; getprop ro.boot.verifiedbootstate; dumpsys bluetooth_manager 2>/dev/null | grep -m1 'crashed'"
  } | tee "$OUT/hard-criteria.txt"
fi

echo "[out] $OUT"
