#!/usr/bin/env bash
# bench.sh -- the ignition harness that makes progress measurable (round112).
#
# Why: "95% over n boots" needs a carrier.  Until now every ignition was scored
# by hand from a log, and the result lived only in prose, so the same ground was
# re-bought repeatedly.  This script drives one full app-domain ignition and
# appends ONE machine-readable row per run to work/bench-results.csv.
#
# Usage:
#   work/bench.sh run   [recipe] [binary-glNNN]   one ignition + score + CSV row
#   work/bench.sh score <logdir>                  score an existing run directory
#   work/bench.sh verify                          post-run device safety check (IRON RULES)
#   work/bench.sh csv                             show the results table
#
# Safety (project iron rules, enforced here):
#   * never leaves the device permissive  -> `verify` checks enforce/checkreqprot
#   * never fires unattended              -> `run` requires CONFIRM=yes in the env
#   * always verifies after firing        -> bootid + system_server + label probe
#
# Exit codes: 0 ok, 3 device not safe, 4 refused (no confirmation), 5 no device
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
# NOTE: MSYS_NO_PATHCONV is set PER ADB CALL, never exported globally -- a global
# export breaks the gradle wrapper ("ClassNotFoundException: GradleWrapperMain").
adb() { MSYS_NO_PATHCONV=1 command adb "$@"; }
JAVA_HOME_WIN="C:/Program Files/Java/jdk-21.0.11"

CSV="$ROOT/work/bench-results.csv"
PKG=io.github.ghostlock.dace
ACT="$PKG/.MainActivity"
# The screen the run can be seen on (see RunActivity): BFU-visible, shows the
# payload log live.  The direct trigger uses it so a running ignition is not a
# blank display.
RUNACT="$PKG/.RunActivity"
PSH=/data/local/tmp

say()  { printf '== %s\n' "$*"; }
die()  { printf '!! %s\n' "$*" >&2; exit "${2:-1}"; }

dev()  { adb shell "$@" 2>&1 | tr -d '\r'; }
alive(){ [ -n "$(adb devices | awk 'NR>1 && $2=="device"{print $1}')" ]; }
# pull "key=value" out of a one-line score record
field() { printf '%s' "$2" | sed -n "s/.*$1=\([^ ]*\).*/\1/p"; }

# --------------------------------------------------------------- device safety
verify() {
  local out
  assert_device || return 3
  out="$(dev 'echo "enforce=$(cat /sys/fs/selinux/enforce) checkreqprot=$(cat /sys/fs/selinux/checkreqprot)"; \
               echo "bootid=$(cat /proc/sys/kernel/random/boot_id)"; \
               echo "payload=$(ps -A -o NAME | grep -c libghostlock64) magiskd=$(ps -A -o NAME | grep -c magiskd)"; \
               echo "ss=$(ps -A -o NAME | grep -c system_server) zygote=$(ps -A -o NAME | grep -c zygote)"; \
               touch /data/local/tmp/.bchk; ls -Z /data/local/tmp/.bchk 2>/dev/null | sed "s/^/label=/"; rm -f /data/local/tmp/.bchk')"
  printf '%s\n' "$out"
  local enf; enf="$(printf '%s\n' "$out" | sed -n 's/^enforce=\([0-9-]*\).*/\1/p')"
  local crq; crq="$(printf '%s\n' "$out" | sed -n 's/^enforce=[0-9-]* checkreqprot=\([0-9-]*\).*/\1/p')"
  local ss;  ss="$(printf '%s\n' "$out" | sed -n 's/^ss=\([0-9]*\).*/\1/p')"
  if [ "$enf" != "1" ] || [ "$crq" != "0" ]; then
    printf '** DEVICE NOT SAFE: enforce=%s checkreqprot=%s -- reboot to restore, do NOT leave it\n' "$enf" "$crq" >&2
    return 3
  fi
  [ "${ss:-0}" -ge 1 ] || { printf '** system_server missing\n' >&2; return 3; }
  say "device safe: enforce=1 checkreqprot=0 system_server=$ss"
  return 0
}

# --------------------------------------------------------------- device guard
# This harness INSTALLS AN APK and REBOOTS whatever is attached, so it must
# refuse to touch anything but the target watch.  Measured 2026-10-03 23:48: a
# Xiaomi MI 9T Pro (raphael) became the only attached device, so an entire
# ignition installed our APK on it and rebooted it.  Nothing broke -- the
# payload refused to run without offsets for that kernel (4.14.357-Alchemy,
# runner rc=255) -- but a run that silently targets another device is worse than
# one that fails: it invalidates the measurement too.  Someone's rooted phone is
# not a test fixture.
DEVICE_EXPECT="${DEVICE_EXPECT:-dace}"          # ro.product.device of the watch
SERIAL_EXPECT="${SERIAL_EXPECT:-C101X36101815}"
assert_device() {
  local list; list="$(adb devices | awk 'NR>1 && $2=="device"{print $1}')"
  [ -n "$list" ] || die "no device attached" 5
  # Prefer the expected serial when several devices are attached -- the phone
  # being plugged in at the same time must not block the harness, and it must
  # certainly not be selected by accident.
  local dev=""
  if printf '%s\n' "$list" | grep -qx "$SERIAL_EXPECT"; then
    dev="$SERIAL_EXPECT"
  elif [ "$(printf '%s\n' "$list" | grep -c .)" -eq 1 ]; then
    dev="$(printf '%s' "$list")"
  else
    die "several devices attached ($(printf '%s' "$list" | tr '\n' ' ')) and none is $SERIAL_EXPECT -- set ANDROID_SERIAL" 5
  fi
  local prod; prod="$(MSYS_NO_PATHCONV=1 command adb -s "$dev" shell getprop ro.product.device 2>/dev/null | tr -d '\r')"
  if [ "$prod" != "$DEVICE_EXPECT" ]; then
    printf '** REFUSING: device %s reports ro.product.device=%s, not %s\n' \
           "$dev" "${prod:-<empty>}" "$DEVICE_EXPECT" >&2
    printf '** this harness may only install/reboot the %s watch.\n' "$DEVICE_EXPECT" >&2
    printf '** plug the watch back in, or override DEVICE_EXPECT/SERIAL_EXPECT deliberately.\n' >&2
    return 5
  fi
  # Pin every subsequent adb call (this script AND anything it execs, e.g.
  # alerts.sh) to that one device.
  export ANDROID_SERIAL="$dev"
  say "device guard: serial=$dev product=$prod selected (ANDROID_SERIAL pinned)"
  return 0
}

# ---------------------------------------------------------------------- scoring
# Scores a run directory that contains payload.log and (optionally) dmesg-ramoops-0.txt
score() {
  local d="$1"
  local pl="$d/payload.log" dm="$d/dmesg-ramoops-0.txt"
  local w1=0 doors=0 w3=0 panic=0 stage="" sec=0
  [ -f "$pl" ] && {
    grep -qa 'enforce=0 -- write LANDED' "$pl" && w1=1
    grep -qa 'payload: doors open'       "$pl" && doors=1
    # W3 has TWO acceptable pieces of evidence.  The payload prints the success
    # line when its own verify passes; `W3 beacon: the CHILD reports seccomp=0`
    # is that verify (the child reading its own /proc/self/status).  Accept both
    # so a run where the beacon answered but a later stage died is not scored
    # as "W3 never happened".
    if grep -qa 'child seccomp fully bypassed' "$pl" ||
       grep -qa 'W3 beacon: THE TASK WE WROTE (the leader) reports seccomp=0' "$pl"; then
      w3=1
    fi
    stage="$(grep -aoE '\[T\+[0-9]+ms\]' "$pl" | tail -1 | tr -dc '0-9')"
  }
  if [ -f "$dm" ]; then
    # A "panic" is any kernel-side fatal ending, not only the paging-fault text:
    # measured 2026-10-03 19:55 the run ended in `BUG_ON(w->lock != lock)` ->
    # "kernel BUG at kernel/locking/rtmutex_common.h:118" + "Internal error:
    # Oops - BUG", which contains neither 'Kernel panic' nor 'Unable to handle',
    # so this column read 0 while the device had in fact panicked
    # (ro.boot.bootreason = kernel_panic,bug).  Also fold in the boot reason.
    grep -qa 'Kernel panic\|Unable to handle\|kernel BUG at\|Internal error: Oops' "$dm" && panic=1
    # The crash site must come from the `pc :` line **of OUR oops block**.
    # Three distinct traps here, all measured on 2026-10-03:
    #  1. the old extractor took the first `rt_mutex_adjust_prio_chain+0x..`
    #     anywhere in the file -- in this kernel's format the `lr :` line and the
    #     call trace also name that symbol, so 22:02's real pc (`rb_erase+0x140`)
    #     was recorded as `rt_mutex_adjust_prio_chain+0x5a4`;
    #  2. taking the first `pc :` is worse: 22:35's pstore contains an UNRELATED
    #     driver oops first (`Comm: irq/187-qcom-sl`, __alloc_pages_slowpath,
    #     40 s) before ours (253 s);
    #  3. so the block must be selected by `Comm: libghostlock64`.
    # Fallback (no payload oops) keeps the old symbol grep so a non-payload
    # panic still gets a site.
    sec="$(awk '
      /Comm: libghostlock64/ { want=1; next }
      want && /pc : /        { sub(/.*pc : /,""); sub(/\/0x.*/,""); print; exit }
    ' "$dm")"
    if [ -z "$sec" ]; then
      sec="$(grep -aoE 'rt_mutex_adjust_prio_chain\+0x[0-9a-f]+' "$dm" | head -1)"
    fi
  fi
  case "$(cat "$d/bootreason.txt" 2>/dev/null)" in
    *panic*|*oops*|*BUG*) panic=1 ;;
  esac
  [ -n "${stage:-}" ] || stage=0
  printf 'w1_landed=%s doors_open=%s w3_bypassed=%s panic=%s last_stage_ms=%s crash_site=%s\n' \
         "$w1" "$doors" "$w3" "$panic" "$((stage/1000))s" "${sec:-none}"
}

# ------------------------------------------------------------------------- run
cmd_run() {
  local recipe="${1:-$ROOT/work/recipe/dace-5.15.144.env}"
  local bin="${2:-}"
  [ "$(id -u)" != "0" ] || true
  alive || die "no device" 5
  assert_device || return 5
  [ "${CONFIRM:-}" = "yes" ] || {
    echo "refusing: this WILL reboot the watch and may leave it in a kernel panic."
    echo "re-run as:  CONFIRM=yes work/bench.sh run [recipe] [binary]"
    return 4
  }
  [ -f "$recipe" ] || die "no recipe at $recipe"

  local bsha; bsha="$(sha256sum "$recipe" | cut -c1-12)"
  local rname; rname="$(basename "$recipe")"

  say "recipe=$rname sha=$bsha"
  # 1. recipe -> asset -> APK
  # sync.sh gets an ABSOLUTE path (it cd's to work/recipe first, so a relative
  # one resolves wrong and -- without this check -- it exits 1 SILENTLY into
  # >/dev/null, leaving the PREVIOUS run's asset in the APK: measured 20:15,
  # where exp-fresh-nopresteil ran with presteal=1).  Then VERIFY the asset
  # really carries this recipe's effective keys -- the same "wanted vs shipped"
  # check the runner sha gets.
  local eff_src eff_dst recipe_abs
  recipe_abs="$(cd "$(dirname "$recipe")" && pwd)/$(basename "$recipe")"
  eff_src="$(grep -vE '^\s*#|^\s*$' "$recipe" | grep -c '=')"
  ( cd "$ROOT/work/recipe" && ./sync.sh "$recipe_abs" >/dev/null ) \
    || die "recipe sync failed (see sync.sh output)" 4
  eff_dst="$(grep -vE '^\s*#|^\s*$' "$ROOT/work/GhostLockApp/app/src/main/assets/ghostlock/recipe.env" | grep -c '=')"
  [ "$eff_src" = "$eff_dst" ] || die "asset key count $eff_dst != recipe $eff_src -- sync did not take" 4
  say "recipe asset synced: $eff_dst effective keys"
  if [ -n "$bin" ]; then
    [ -f "$bin" ] || die "no runner at $bin" 2
    for abi in arm64-v8a armeabi-v7a; do
      cp "$bin" "$ROOT/work/GhostLockApp/app/src/main/jniLibs/$abi/libghostlock64.so" \
        || die "could not place runner into jniLibs/$abi" 2
    done
    cp "$bin" "$ROOT/work/GhostLockApp/app/src/main/cpp/runner/libghostlock64.so" \
      || die "could not place runner into cpp/runner" 2
    # A copy that silently failed makes the run test the PREVIOUS binary, and
    # nothing downstream can tell: measured twice on 2026-10-03 (18:29 install,
    # 19:45 runner copy).  Verify the placed file really is what we asked for.
    local placed; placed="$(sha256sum "$ROOT/work/GhostLockApp/app/src/main/jniLibs/arm64-v8a/libghostlock64.so" | cut -d' ' -f1)"
    local wanted; wanted="$(sha256sum "$bin" | cut -d' ' -f1)"
    [ "$placed" = "$wanted" ] || die "runner copy mismatch (placed ${placed:0:12} != ${wanted:0:12})" 2
    say "runner <- $bin"
  fi
  local bsha256; bsha256="$(sha256sum "$ROOT/work/GhostLockApp/app/src/main/jniLibs/arm64-v8a/libghostlock64.so" | cut -c1-12)"
  say "runner sha=$bsha256"
  local APK_R="$ROOT/work/GhostLockApp/app/build/outputs/apk/debug/app-debug.apk"
  # 2. build + install  (FAST=1 skips the gradle step when the runner binary and
  #    the recipe asset are UNCHANGED -- the APK already carries them.  Saves ~30 s
  #    per run, which matters a lot when every run is a lottery draw.)
  if [ "${FAST:-0}" = "1" ] && [ -f "$ROOT/work/GhostLockApp/app/build/outputs/apk/debug/app-debug.apk" ] && \
     [ "$(cat "$ROOT/work/.fast_so_sha" 2>/dev/null)" = "$bsha256" ] && \
     [ "$(cat "$ROOT/work/.fast_recipe_sha" 2>/dev/null)" = "$bsha" ]; then
    say "FAST: reusing the installed APK (runner+recipe unchanged)"
    ( cd "$(dirname "$APK_R")" && adb install -r -g "$(basename "$APK_R")" 2>/dev/null ) | tail -1 || true
  else
  # A FAILED build must stop the run: measured 2026-10-04 22:43, where a util.c
  # syntax break left the previous APK in place and the harness happily installed
  # and fired it, producing a whole run of data for the WRONG binary.
  ( cd "$ROOT/work/GhostLockApp" && export JAVA_HOME="$JAVA_HOME_WIN" && ./gradlew :app:assembleDebug --console=plain 2>&1 | tail -3 ) \
    | grep -qaE 'BUILD SUCCESSFUL' || die "gradle build failed -- refusing to install a stale APK" 1
    printf '%s' "$bsha256" > "$ROOT/work/.fast_so_sha"
    printf '%s' "$bsha"    > "$ROOT/work/.fast_recipe_sha"
  fi
  local apk="$ROOT/work/GhostLockApp/app/build/outputs/apk/debug/app-debug.apk"
  [ -f "$apk" ] || die "APK missing -- build failed" 1
  # NOTE: install with a RELATIVE path from inside the dir.  adb() disables MSYS
  # path conversion (needed so device paths survive intact), which also means an
  # absolute /e/... path would reach Windows adb unconverted and fail to stat.
  ( cd "$(dirname "$apk")" && adb install -r -g "$(basename "$apk")" ) | tail -1
  dev "pm grant $PKG android.permission.WRITE_SECURE_SETTINGS" >/dev/null
  # The APK must actually carry the recipe asset, and the app must actually parse
  # it -- otherwise a "recipe" run silently tests the previous build's hardcoded
  # values (measured 18:29: an install that failed for path reasons made a whole
  # ignition meaningless).
  dev "am force-stop $PKG" >/dev/null; sleep 1
  adb logcat -c >/dev/null 2>&1
  dev "am start -n $ACT --ez selfcheck true" >/dev/null; sleep 4
  local recipe_log; recipe_log="$(dev "logcat -d -s GhostLock:V" | grep -a 'recipe:' | tail -1)"
  say "recipe asset: ${recipe_log:-<none>}"
  printf '%s\n' "$recipe_log" | grep -qa 'keys from ghostlock/recipe.env' \
    || die "the app did not load the recipe asset (stale APK?); refusing to fire" 4

  # 3./4. TRIGGER.  Two regimes, recorded in the CSV as its own column because
  # they are not the same measurement:
  #   direct (default) -- start the exploit through MainActivity's own headless
  #       entry point (--ez autorun true) WITHOUT rebooting.
  #       Why that is legitimate: the payload is configured for the BFU flow
  #       (GHOSTLOCK_CE=locked) and the watch is never unlocked, so the state the
  #       exploit wants is the state it is already in.  The reboot only existed
  #       to reach BFU and to satisfy BootReceiver -- it costs 90-120 s per
  #       ignition, and after an attempt that panicked the device has already
  #       rebooted by itself anyway.
  #   reboot -- the old arm-then-reboot path, kept for A/B and for any run that
  #       needs a demonstrably fresh boot.
  # NOTE: a direct run inherits whatever the previous run left behind (e.g. a
  # permissive SELinux), which is why the recipe sets GHOSTLOCK_FORCE_W1=1.
  local trigger="${TRIGGER:-direct}"
  local boot_before; boot_before="$(dev 'cat /proc/sys/kernel/random/boot_id')"
  local t0; t0="$(date +%F_%H%M%S)"
  if [ "$trigger" = "reboot" ]; then
    dev "am start -n $ACT --ez dryrun false --ez arm true" >/dev/null
    sleep 3
    dev "am start -n $ACT --ez selfcheck true" >/dev/null
    sleep 4
    local selfchk; selfchk="$(dev "logcat -d -s GhostLock:V" | grep -a 'self-check: armed' | tail -1)"
    say "pre-flight: $selfchk"
    printf '%s\n' "$selfchk" | grep -qa 'armed=true' || die "not armed; aborting before ignition" 4
    say "FIRING at $t0 via REBOOT trigger (do not touch it)"
    adb logcat -c >/dev/null 2>&1
    adb reboot >/dev/null
    # BOUNDED wait for adbd: a plain `adb wait-for-device` blocks forever when
    # the watch never comes back (measured 2026-10-03 21:35: 15+ minutes of
    # silence with no output and no sound).
    local waited=0
    until adb devices 2>/dev/null | awk 'NR>1 && $2=="device"{f=1} END{exit !f}'; do
      if [ "$waited" -ge 180 ]; then
        say "device did not come back to adb within 180s -- aborting"
        bash "$HERE/alerts.sh" play fail >/dev/null 2>&1 || true
        return 5
      fi
      sleep 3
      waited=$((waited + 3))
    done
    [ "$waited" -gt 0 ] && say "device back on adb after ${waited}s"
    # The panic gate compares boot ids; in reboot mode the run's OWN boot is the
    # post-reboot one, so re-sample here -- the pre-reboot id would make every
    # reboot-mode run score panic=1 and (worse) let the crash_site be read from
    # the PREVIOUS boot's stale pstore (measured 15:49, where a clean rc=1 run
    # was scored panic=1 with the previous run's +0x1b0).
    boot_before="$(dev 'cat /proc/sys/kernel/random/boot_id' | tr -d '\r')"
  else
    say "FIRING at $t0 via DIRECT trigger (no reboot; RunActivity autorun)"
    dev "am force-stop $PKG" >/dev/null 2>&1
    adb logcat -c >/dev/null 2>&1
    # Start the RUN SCREEN, not MainActivity: RunActivity is BFU-visible and
    # renders the payload log, so the watch is not a blank screen during the run.
    dev "am start -n $RUNACT --ez autorun true --ez dryrun false" >/dev/null 2>&1
  fi
  # Audible status for the whole (untouchable) window, and an EARLY exit as soon
  # as there is a verdict: work/alerts.sh plays
  #   Windows Proximity Connection.wav   when the payload starts running
  #   Windows Proximity Notification.wav on success
  #   chord.wav                          on panic / give-up / timeout
  # Set ALERT_MUTE=1 to keep it silent.
  # 600 s, not 330: DIRECT runs observed 2026-10-04 ran 4.5-10 min end to end, and the
  # watcher exits EARLY the moment a verdict appears (it now re-reads the payload log
  # via dumplog every ~30 s instead of trusting the live logcat mirror, which dies
  # mid-run).  So a longer window costs nothing when things go well and stops us from
  # killing a working payload from behind.
  bash "$HERE/alerts.sh" wait 600 "$trigger" || true

  # 5. collect.  The dump is a re-print of the payload's own stdout log, which
  #    the app keeps in its DEVICE-PROTECTED dir; so it can only be collected
  #    once the app is actually able to serve it.  A fixed 8 s window measured
  #    2026-10-03 21:00 produced an EMPTY payload.log for a run that had in fact
  #    reached W3 (W1 landed, W2 closed, `doors open`, W3 routed) -- and the row
  #    was scored w1_landed=0 doors_open=0 w3_bypassed=0.  Retry until the app
  #    answers, and keep the largest answer seen.
  local d="$ROOT/work/bench-$t0"; mkdir -p "$d"
  : > "$d/payload.log"
  for try in 1 2 3 4 5; do
    adb logcat -c >/dev/null 2>&1
    dev "am start -n $ACT --ez dumplog true" >/dev/null 2>&1
    sleep 15
    dev "logcat -d -s GhostLock:V" | grep -a 'PL|' > "$d/payload.log.try" 2>/dev/null || true
    # The app also logs a one-line summary ("payload-log: N lines" / "no file").
    # When PL| comes back empty, THIS is the only way to tell "the file is
    # gone" from "the intent never reached the activity" -- measured 12:24,
    # where five retries saw zero PL lines and we could not tell which.
    dev "logcat -d -s GhostLock:V" | grep -a 'payload-log:' >> "$d/dump-diag.txt" 2>/dev/null || true
    if [ -s "$d/payload.log.try" ] &&
       [ "$(wc -l < "$d/payload.log.try")" -ge "$(wc -l < "$d/payload.log")" ]; then
      mv "$d/payload.log.try" "$d/payload.log"
    else
      rm -f "$d/payload.log.try"
    fi
    if grep -qa 'mcast route enter' "$d/payload.log"; then
      say "payload log collected on dump attempt $try ($(wc -l < "$d/payload.log") lines)"
      break
    fi
    say "dump attempt $try: payload.log has $(wc -l < "$d/payload.log") lines; retrying"
  done
  dev 'cat /sys/fs/pstore/dmesg-ramoops-0' > "$d/dmesg-ramoops-0.txt" 2>/dev/null
  dev 'getprop ro.boot.bootreason' > "$d/bootreason.txt"
  dev "logcat -d -s GhostLock:V" | grep -aE 'boot:|status ->|runner|payload-log:' > "$d/app.log"

  local row; row="$(score "$d")"
  # PANIC GATE.  `ro.boot.bootreason` describes how the CURRENT boot started, so
  # in DIRECT mode (no reboot) it still holds the previous boot's panic reason --
  # measured 00:20, where that made this harness shout FAIL after 8 s and collect
  # a run that was still in progress.  A real panic reboots us, so the flag is
  # only trusted when the boot id actually changed.
  local boot_after; boot_after="$(dev 'cat /proc/sys/kernel/random/boot_id' | tr -d '\r')"
  if [ -n "$boot_after" ] && [ "$boot_after" = "$(printf '%s' "$boot_before" | tr -d '\r')" ]; then
    row="$(printf '%s' "$row" | sed 's/panic=1/panic=0/; s/crash_site=[^ ]*/crash_site=none-boot-unchanged/')"
    say "note: boot id unchanged during the run -> panic/crash_site cleared (a real panic reboots)"
    printf 'no-reboot-during-run (bootreason here is stale: %s)\n' "$(cat "$d/bootreason.txt" 2>/dev/null)" > "$d/bootreason.txt"
  fi
  say "score: $row"
  say "payload log lines: $(wc -l < "$d/payload.log")"

  # 6. RESTORE.  In reboot mode the reboot itself restored SELinux; in DIRECT
  #    mode nothing did -- and the payload says so itself ("SELinux restore
  #    through root FAILED ... REBOOT NOW").  Iron rule #1: never leave the
  #    device permissive, so check and reboot if needed.
  local enf_now; enf_now="$(dev 'cat /sys/fs/selinux/enforce' | tr -d '\r')"
  local crq_now; crq_now="$(dev 'cat /sys/fs/selinux/checkreqprot' | tr -d '\r')"
  if [ "$enf_now" != "1" ] || [ "$crq_now" != "0" ]; then
    say "RESTORING: enforce=$enf_now checkreqprot=$crq_now -- rebooting (kernel state resets at boot)"
    adb reboot >/dev/null 2>&1
    local w2=0
    until adb devices 2>/dev/null | awk 'NR>1 && $2=="device"{f=1} END{exit !f}'; do
      if [ "$w2" -ge 180 ]; then say "device did not return after the restore reboot"; break; fi
      sleep 3; w2=$((w2 + 3))
    done
    sleep 25
  fi

  # 7. safety + csv
  local safe=1; verify || safe=0
  local be; be="$(cat "$d/bootreason.txt" 2>/dev/null)"
  csv_row "$t0" "$rname" "$bsha" "$bsha256" "$boot_before" "$be" "$row" "$safe" "$d" "$trigger"
  say "csv row appended to $CSV"
  [ "$safe" = 1 ] || return 3
  return 0
}

# ------------------------------------------------------------------- csv helpers
CSV_HEAD="timestamp,recipe,recipe_sha,runner_sha,bootid_before,bootreason,w1_landed,doors_open,w3_bypassed,panic,last_stage_ms,crash_site,safe,logdir,trigger"
csv_init() { [ -f "$CSV" ] || echo "$CSV_HEAD" > "$CSV"; }

csv_row() {  # t0 recipe rsha brsha bootbefore bootreason scoreline safe logdir trigger
  local t0="$1" rn="$2" rs="$3" bs="$4" bb="$5" be="$6" row="$7" safe="$8" d="$9"
  local trig="${10:-?}"
  csv_init
  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
     "$t0" "$rn" "$rs" "$bs" "$bb" "${be//,/ }" \
     "$(field w1_landed "$row")" "$(field doors_open "$row")" \
     "$(field w3_bypassed "$row")" "$(field panic "$row")" \
     "$(field last_stage_ms "$row")" "$(field crash_site "$row")" \
     "$safe" "$d" "$trig" >> "$CSV"
}

# `column` reads stdin when it does not like its arguments, which hangs this
# script instead of failing (hit 2026-10-03 20:0x).  Print the CSV as-is: it is
# the machine-readable record; readability is secondary.
csv() { csv_init; cat "$CSV"; }

# Score every historical run directory so the table covers runs made before this
# harness existed -- that is what makes "are we actually advancing?" answerable.
cmd_scoreall() {
  csv_init
  local n=0 d f
  for d in "$ROOT"/work/run*-2026* "$ROOT"/work/bench-*; do
    [ -d "$d" ] || continue
    # skip a directory that already has a row (match on the logdir column)
    grep -q ",$d\$" "$CSV" && continue
    f="$d/payload.log"
    [ -f "$f" ] || continue
    local row; row="$(score "$d")"
    csv_row "$(basename "$d")" "(historical)" "-" "-" "-" \
             "$(cat "$d/bootreason.txt" 2>/dev/null)" "$row" "?" "$d"
    n=$((n+1))
  done
  say "scored $n historical run(s)"
  csv
}

case "${1:-}" in
  run)    shift; cmd_run "$@" ;;
  score)  shift; score "${1:?logdir}" ;;
  score-all) cmd_scoreall ;;
  verify) verify ;;
  csv)    csv ;;
  *) sed -n '2,20p' "$0"; exit 2 ;;
esac
