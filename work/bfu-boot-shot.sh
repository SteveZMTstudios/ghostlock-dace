#!/usr/bin/env bash
# =============================================================================
# bfu-boot-shot.sh -- ONE instrumented BFU self-bootstrap attempt.
#
# PRECONDITION: the app has ALREADY been armed, i.e. MainActivity was started
# with `--ez arm true` and the log said
#   "armed by intent: next boot will jailbreak (BFU)".
# `Jailbreak.sp()` is a DEVICE-PROTECTED context (createDeviceProtectedStorage
# Context), so arming works at BFU and survives the reboot.
#
# WHAT IT DOES: reboots, then watches the boot where BootReceiver fires
# ExploitService (app domain, no Shizuku, no PC involvement in the run itself).
# The cable stays in ONLY so this driver can read the evidence; the run path is
# identical with it out -- nothing in BootReceiver/ExploitService touches adb.
#
# WHAT CAN BE JUDGED FROM HERE, and what CANNOT:
#   The app-domain payload sets GHOSTLOCK_HOME to the app's DEVICE-PROTECTED
#   files dir, so its `su`, file channel and status file all live under
#   /data/data/... , which `adb shell` cannot read (SELinux denies
#   shell -> app_data_file even at mode 644 -- measured 2026-10-06 00:13).
#   So the honest adb-side evidence is:
#     1. the payload's OWN logcat stream (tag google_poc_app, mirrored by the
#        JNI shim) -- "doors open" / "shell up" / the uid beacon;
#     2. the app's own stage log (tag GhostLock) -- boot: firing / done / failed;
#     3. `getenforce` -- the payload flips SELinux and the recipe ships
#        KEEP_PERMISSIVE=1, so a flip to Permissive is a real signal;
#     4. boot_id (did it panic?) and ro.boot.flash.locked (must stay 1).
#   A `su -c id` FROM ADB IS NOT AVAILABLE ON THIS ROUTE. Do not claim it.
#
# Safety: /data only. Records everything; never reboots beyond the one asked for.
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
OUT="bfu-shot-$(date '+%m%d_%H%M%S')"
mkdir -p "$OUT"
WAIT="${WAIT:-300}"

sh_() { timeout 30 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }
online() { [ "$(timeout 5 adb $SERIAL get-state 2>/dev/null | tr -d '\r')" = "device" ]; }
bid() { sh_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null' | head -1; }
is_bootid() { echo "$1" | grep -qE '^[0-9a-fA-F]{8}-'; }

online || { echo "[fatal] device not online"; exit 3; }

# ---- pre-flight: is it armed, and is the payload the one we think? ----------
echo "[preflight] $(date '+%H:%M:%S')"
{
  echo "### boot BEFORE the armed boot"
  echo "boot_id=$(bid)"
  sh_ "getprop ro.boot.flash.locked; getprop ro.boot.verifiedbootstate; getenforce; \
       dumpsys user 2>/dev/null | grep -m1 'Unlock time'; grep -m1 ^MemFree /proc/meminfo"
} | tee "$OUT/regime-preflight.txt"
PRE_BOOT="$(bid)"

# ---- the one reboot --------------------------------------------------------
echo "[reboot] asking the device to reboot -- the ARMED boot is what we are testing"
adb $SERIAL reboot >/dev/null 2>&1
for i in $(seq 1 40); do online || break; sleep 3; done   # wait for it to drop
for i in $(seq 1 60); do online && break; sleep 5; done   # wait for it to come back
online || { echo "[fatal] device never came back"; exit 3; }

POST_BOOT="$(bid)"
echo "[boot] pre=${PRE_BOOT:0:8} post=${POST_BOOT:0:8}"
echo "$PRE_BOOT" > "$OUT/boot-pre.txt"; echo "$POST_BOOT" > "$OUT/boot-post.txt"

# ---- watch the boot --------------------------------------------------------
HOST_LC="$OUT/logcat.txt"
( timeout $((WAIT + 90)) adb $SERIAL logcat -v time \
    -s GhostLock:V google_poc_app:V Shizuku:V Service:V AndroidRuntime:E \
    > "$HOST_LC" 2>&1 & )
sleep 2

res="timeout"; t=0
while [ "$t" -lt "$WAIT" ]; do
  sleep 15; t=$((t + 15))
  snap="$(sh_ "echo bi=\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null); \
               echo enf=\$(getenforce 2>/dev/null); \
               echo doors=\$(logcat -d -s google_poc_app:V 2>/dev/null | grep -c 'doors open'); \
               echo fired=\$(logcat -d -s GhostLock:V 2>/dev/null | grep -c 'boot: firing'); \
               echo done=\$(logcat -d -s google_poc_app:V 2>/dev/null | grep -cE 'exploit complete|failed after|REFUSING to ignite|gave up')")"
  gv() { printf '%s\n' "$snap" | grep -m1 "^$1=" | cut -d= -f2- | tr -d ' \r'; }
  bi="$(gv bi)"; enf="$(gv enf)"; doors="$(gv doors)"; fired="$(gv fired)"; dn="$(gv done)"
  echo "  [t=${t}s] bi=${bi:0:8} enf=$enf fired=$fired doors=$doors done=$dn"
  if ! is_bootid "$bi"; then res="PANIC(offline)"; break; fi
  [ "$bi" != "$POST_BOOT" ] && { res="PANIC(reboot)"; break; }
  case "$doors" in ''|*[!0-9]*) ;; 0) ;; *) res="DOORS-OPEN"; break ;; esac
  case "$dn"    in ''|*[!0-9]*) ;; 0) ;; *) res="finished(no doors)"; break ;; esac
done
echo "[verdict] $res (t=${t}s)"

sleep 5
timeout 30 adb $SERIAL shell "cat /sys/fs/pstore/dmesg-ramoops-0" > "$OUT/ramoops.txt" 2>/dev/null
{
  echo "### final"
  echo "boot_id=$(bid)  pre=$PRE_BOOT"
  sh_ "getprop ro.boot.flash.locked; getprop ro.boot.verifiedbootstate; getenforce; \
       grep -m1 ^MemFree /proc/meminfo; dumpsys user 2>/dev/null | grep -m1 'Unlock time'; \
       ps -A -o PID,USER,NAME 2>/dev/null | grep -E 'ghostlock|libghostlock|magisk' | head"
} | tee "$OUT/regime-final.txt"

echo
echo "--- payload's own stream (google_poc_app) ---"
grep -a "google_poc_app" "$OUT/logcat.txt" 2>/dev/null | sed 's/^/  /' | tail -25
echo "--- app stage (GhostLock) ---"
grep -a "GhostLock" "$OUT/logcat.txt" 2>/dev/null | sed 's/^/  /' | tail -15
pc="$(grep -ahoE 'rt_mutex_adjust_prio_chain\+0x[0-9a-f]+' "$OUT/ramoops.txt" 2>/dev/null | tail -1)"
[ -n "${pc:-}" ] && echo "[verdict] pc=$pc"
echo "[out] $OUT"
