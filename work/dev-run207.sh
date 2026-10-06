#!/system/bin/sh
# Device-side launcher for a shell-domain GhostLock run (Steve-approved protocol).
# Detached by the caller via `setsid`; logs to /data/local/tmp/gl.out.
# NOTE: touches only /data (allowed).  No partition writes, no persist writes.
cd /data/local/tmp || exit 1
export GHOSTLOCK_RECIPE=/data/local/tmp/recipe.env
export GHOSTLOCK_HOME=/data/local/tmp
echo "=== launch $(date) boot_id=$(cat /proc/sys/kernel/random/boot_id) ===" >>/data/local/tmp/gl.out
exec ./gl207 >>/data/local/tmp/gl.out 2>&1
