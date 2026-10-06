#!/bin/bash
# recon.sh -- READ-ONLY device recon / hardware health gate for dace.
#
#   work/recon.sh          full baseline (identity, security, hardware, runtime)
#   work/recon.sh health   fast post-attempt hardware health check
#
# HARD RULES (Steve, 2026-10-05):
#   * NEVER writes to the device.  Read-only commands only.
#   * Refuses to run against anything that is not `dace`.
#   * The device must stay usable; after any failed attempt / reboot, run
#     `work/recon.sh health` FIRST and confirm Bluetooth & friends are intact
#     before doing anything else.
#   * With the bootloader locked, writing any partition other than /cache and
#     /data bricks the device permanently.  This script does not touch any.
set -o pipefail
export MSYS_NO_PATHCONV=1

SERIAL="${ANDROID_SERIAL:-}"
WANT_DEV="dace"

die() { echo "REFUSING: $*" >&2; exit 5; }

# ---- device assertion (before anything else) ------------------------------
if [ -z "$SERIAL" ]; then
  SERIAL="$(adb devices -l 2>/dev/null | awk '/ device /{print $1}' | head -1)"
fi
[ -n "$SERIAL" ] || die "no adb device attached"
export ANDROID_SERIAL="$SERIAL"
dev="$(timeout 20 adb shell getprop ro.product.device 2>/dev/null | tr -d '\r')"
[ "$dev" = "$WANT_DEV" ] || die "attached device is '$dev', not '$WANT_DEV' (serial $SERIAL)"
echo "== target: $SERIAL  ($dev) =="

sh_() { timeout 60 adb shell "$1" 2>&1 | tr -d '\r'; }

if [ "$1" = "health" ]; then
  echo "--- uptime / bootreason ---"
  sh_ 'cat /proc/uptime'
  sh_ 'getprop ro.boot.bootreason; getprop sys.boot_completed; getprop init.svc.bootanim'
  echo "--- SELinux (must be Enforcing / 0) ---"
  sh_ 'getenforce; cat /sys/fs/selinux/checkreqprot 2>/dev/null; cat /sys/fs/selinux/enforce 2>/dev/null'
  echo "--- Bluetooth ---"
  sh_ 'dumpsys bluetooth_manager 2>/dev/null | grep -E "enabled:|state:|address:|Bluetooth crashed"'
  echo "--- WiFi ---"
  sh_ 'dumpsys wifi 2>/dev/null | grep -E "Wi-Fi is|mWifiEnabled|curState" | head -3'
  echo "--- core services alive ---"
  sh_ 'ps -A -o PID,NAME 2>/dev/null | grep -E "system_server|zygote|sensors@|android.hardware.sensors|bluetooth" | head -8'
  echo "--- memory ---"
  sh_ 'grep -E "MemTotal|MemFree|MemAvailable" /proc/meminfo'
  exit 0
fi

echo "--- identity ---"
sh_ 'getprop ro.product.device; getprop ro.build.fingerprint; getprop ro.build.version.security_patch; getprop ro.product.cpu.abilist'
echo "--- kernel ---"
sh_ 'cat /proc/version'
echo "--- boot / lock ---"
sh_ 'getprop ro.boot.verifiedbootstate; getprop ro.boot.flash.locked; getprop ro.boot.bootloader; getprop ro.boot.bootreason'
echo "--- SELinux ---"
sh_ 'getenforce; cat /sys/fs/selinux/checkreqprot 2>/dev/null; cat /sys/fs/selinux/enforce 2>/dev/null'
echo "--- ★ shell-domain seccomp (must be Seccomp: 0) ---"
sh_ 'id; grep -E "^(Seccomp|Seccomp_filters|CapEff|NoNewPrivs):" /proc/self/status'
echo "--- runtime ---"
sh_ 'cat /proc/uptime; grep -E "MemTotal|MemFree|MemAvailable" /proc/meminfo; cat /sys/devices/system/cpu/possible; cat /sys/devices/system/cpu/online'
sh_ 'grep -E "^mm_struct" /proc/slabinfo; ls /proc | grep -c "^[0-9]"'
echo "--- hardware ---"
sh_ 'dumpsys bluetooth_manager 2>/dev/null | grep -E "enabled:|state:|address:|Bluetooth crashed"'
echo "--- our artefacts in /data/local/tmp ---"
sh_ 'ls -la /data/local/tmp 2>/dev/null | tail -20'
echo "--- relevant packages ---"
sh_ 'pm list packages 2>/dev/null | grep -i -E "ghostlock|magisk|shizuku|rizka"'
echo "== recon done (read-only) =="
