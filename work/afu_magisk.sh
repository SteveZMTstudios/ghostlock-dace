#!/system/bin/sh
# First live run of the MagiskSU single-session handoff (gl134).
# Upstream structure untouched; the ONLY new variable is GHOSTLOCK_HANDOFF=magisk,
# and every new step lives inside the root script, i.e. after 'G'.
cd /data/local/tmp || exit 1
L=/data/local/tmp/afu_magisk_$$.log
rm -f "$L" su glroot.sock glroot.info 2>/dev/null
(GHOSTLOCK_CE=unlocked GHOSTLOCK_HANDOFF=magisk GHOSTLOCK_TASK_LEAK=1 \
 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FLUSH=1 \
 nohup ./gl134 >>"$L" 2>&1 </dev/null &)
sleep 55
echo "L=$L"
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -c '^root *gl')"
echo "magiskd=$(ps -A -o USER,NAME 2>/dev/null | grep -c magiskd)"
echo "rootprobe=[$(./su -c 'id' </dev/null 2>/dev/null | tail -1)]"
echo "enforce=$(cat /sys/fs/selinux/enforce 2>/dev/null)"
grep -aE 'state |reclaim:|route won|store bytes|payload creds|doors open|shell up|enforce=|handoff|magisk|W2: cred|second write' "$L" 2>/dev/null | tail -18
echo "--- ksu/magisk log ---"
cat /data/local/tmp/.ghostlock_ksu.log 2>/dev/null | tail -20
