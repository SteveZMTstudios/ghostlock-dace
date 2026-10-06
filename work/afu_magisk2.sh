#!/system/bin/sh
# gl135 first end-to-end run: W2 second write on shape B + MagiskSU handoff.
# Single variable vs the 14:41 run: shape B for the second write (see main.c
# comment at the W2_SECOND block).  Everything else identical.
cd /data/local/tmp || exit 1
L=/data/local/tmp/afu_magisk2_$$.log
rm -f "$L" su glroot.sock glroot.info 2>/dev/null
echo "=== T0 $(date +%H:%M:%S) enforce=$(cat /sys/fs/selinux/enforce) checkreqprot=$(cat /sys/fs/selinux/checkreqprot) ==="
(GHOSTLOCK_CE=unlocked GHOSTLOCK_HANDOFF=magisk GHOSTLOCK_TASK_LEAK=1 \
 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred GHOSTLOCK_FLUSH=1 \
 setsid nohup ./gl135 >>"$L" 2>&1 </dev/null &)
sleep 75
echo "=== T1 $(date +%H:%M:%S) ==="
echo "rootprocs=$(ps -A -o USER,NAME 2>/dev/null | grep -cE '^root *(gl135|ghostleaf)')"
echo "magiskd=$(ps -A -o NAME 2>/dev/null | grep -c magiskd)"
echo "rootprobe=[$(timeout 5 ./su -c 'id' </dev/null 2>/dev/null | tail -1)]"
echo "enforce=$(cat /sys/fs/selinux/enforce) checkreqprot=$(cat /sys/fs/selinux/checkreqprot)"
grep -aE 'child uid|child is root|payload creds|doors open|shell up|handoff|magisk|exploit complete|left permissive|enforcing restored|second write' "$L" | tail -16
echo "--- ksu/magisk log ---"
tail -10 /data/local/tmp/.ghostlock_ksu.log 2>/dev/null
