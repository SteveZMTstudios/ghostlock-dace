#!/usr/bin/env bash
# =============================================================================
# app-verify-interface.sh -- verify the APP's own interfaces after an app-route
# run (no host-side shortcut: every check goes through the app's own directory
# or through `su`, i.e. the paths ExploitService itself uses).
#
# Interfaces under test (see BOOTSTRAP-2026-10-12.md section 4):
#   1. status file        <deviceFilesDir>/jailbreak/status      (ExploitService.statusFile)
#   2. payload log mirror <deviceFilesDir>/jailbreak/payload.log (JNI bridge, survives panic)
#   3. root channel dir   <deviceFilesDir>/(.gllive .glstate glroot.info glroot.sock su)
#   4. su  -> kernel uid  <deviceFilesDir>/su -c id              (= ExploitService.runAsRoot)
#   5. Magisk handoff     dev-magisk-enable.sh over that su      (magisk -v / magisk su -c id)
#
# The absolute path is used for `su` on purpose: the shim resolves its channel
# dir from ${0%/*}, and a relative "./su" would make that ".".  Same reasoning
# as the round157 fix (the shim must not look in /data/local/tmp).
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG="${PKG:-io.github.ghostlock.dace}"
DEV="/data/user_de/0/$PKG"
# The payload's home is the SHIZUKU WORK DIR on that route (ShizukuUserService
# pins GHOSTLOCK_HOME to it and must -- uid 2000 cannot write the app's 0700 dir),
# so read the artefacts from there; ExploitService.payloadHome does the same now.
FILES="${PAYLOAD_HOME:-/data/local/tmp}"
sh_() { timeout 60 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }
ras() { sh_ "run-as $PKG $1"; }

echo "===== 1. status file ====="
sh_ "cat $FILES/jailbreak/status" | sed 's/^/  /'
echo "===== 2. payload log (tail) ====="
sh_ "tail -6 $FILES/jailbreak/payload.log" | sed 's/^/  /'
echo "===== 3. channel dir ====="
sh_ "ls -l $FILES/ | head -20" | sed 's/^/  /'
echo "===== 4. root channel live? ====="
sh_ "export GHOSTLOCK_HOME=$FILES; $FILES/su -c 'echo SU_OK' 2>&1 | head -2" | sed 's/^/  /'
echo "===== 5. END-TO-END: su -c id (asks the KERNEL) ====="
sh_ "$FILES/su -c 'id; getenforce; grep -E \"^(Uid|CapEff|Seccomp):\" /proc/self/status' 2>&1" | sed 's/^/  /'
echo "===== 6. Magisk handoff over that su ====="
sh_ "$FILES/su -c 'mkdir -p /data/adb/magisk /debug_ramdisk/.magisk/busybox && cp -f /data/local/tmp/mstg/* /data/adb/magisk/ 2>/dev/null; ls /data/adb/magisk | tr \"\n\" \" \"' 2>&1" | sed 's/^/  /'
sh_ "$FILES/su -c 'sh /data/local/tmp/mstg/dev-magisk-enable.sh' 2>&1 | tail -25" | sed 's/^/  /'
echo "===== 7. magisk verdict ====="
sh_ "echo -n 'magisk -v: '; $FILES/su -c 'MAGISKTMP=/debug_ramdisk /data/adb/magisk/magisk -v' 2>&1; \
     echo -n 'magisk su: '; $FILES/su -c 'MAGISKTMP=/debug_ramdisk /data/adb/magisk/magisk su -c id' 2>&1; \
     echo -n 'magiskd: '; ps -A -o PID,USER,NAME 2>/dev/null | grep -i magiskd | tr '\n' '|'" | sed 's/^/  /'
