#!/system/bin/sh
# Isolate W1's SIDE EFFECT on the running system.
#
# W1 is the only stage that stores into selinux_state (8 bytes at enforcing:
# 00 / <checkreqprot> / <initialized> / policycap[0..4]).  W2 only touches a
# cred, W3 only clears seccomp.  So `--w1-only` = "the selinux_state store and
# nothing else", which is exactly the variable under test.
#
# Measurement: dumpbox (dumpsys dropbox) is the system's own crash/wtf ledger.
# A system_server RESTART shows up as a 7-entry cluster
#   [AlarmManager] + 5x [SystemServiceRegistry] + [com.google.wear.services]
# so the count of such clusters before/after the run is the signal.
cd /data/local/tmp || exit 1
L=/data/local/tmp/w1probe_$$.log

echo "=== T0 $(date +%H:%M:%S) uptime=$(cut -d. -f1 /proc/uptime)s ==="
echo "enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) checkreqprot=$(cat /sys/fs/selinux/checkreqprot 2>/dev/null)"
echo "wtf_entries_now=$(dumpsys dropbox 2>/dev/null | grep -cE '^2026-.*(_wtf)')"
echo "native_crash_now=$(dumpsys dropbox 2>/dev/null | grep -cE '^2026-.*system_app_native_crash')"
echo "avc=$(cat /sys/fs/selinux/avc/cache_stats 2>/dev/null | head -1)"

echo "--- running gl130 --w1-only ---"
./gl130 --w1-only >"$L" 2>&1
echo "rc=$?"
grep -aE "=== W1|store bytes|taking another|prepare_kernel_page|SELinux permissive|enforce sample|stayed permissive|left permissive" "$L" | tail -10

echo "=== T1 $(date +%H:%M:%S) ==="
echo "enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null) checkreqprot=$(cat /sys/fs/selinux/checkreqprot 2>/dev/null)"
echo "avc=$(cat /sys/fs/selinux/avc/cache_stats 2>/dev/null | head -1)"
echo "L=$L"
