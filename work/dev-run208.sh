#!/system/bin/sh
# Device-side launcher for a shell-domain GhostLock run.
# Detached by the caller via `setsid`; logs to /data/local/tmp/gl.out.
# NOTE: touches only /data (allowed).  No partition writes, no persist writes.
cd /data/local/tmp || exit 1
export GHOSTLOCK_RECIPE=/data/local/tmp/recipe.env
export GHOSTLOCK_HOME=/data/local/tmp
echo "=== launch $(date) boot_id=$(cat /proc/sys/kernel/random/boot_id) bin=$1 ===" >>/data/local/tmp/gl.out
exec ./"${1:-gl208}" >>/data/local/tmp/gl.out 2>&1
