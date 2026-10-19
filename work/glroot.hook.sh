#!/system/bin/sh
# GhostLock TAKEOVER SEAM probe v3.
# gl_run() execl()s `sh -c <this>` and waitpid()s -- so a SLEEP here is a
# write-free observable: the payload cannot reach its next log line until we
# exit.  Measure t("file channel: fds ready") - t("waited ... for the cred pair").
DIR=/data/user_de/0/io.github.ghostlock.dace/files
M=$DIR/glroot_hook_ran.txt
{
  echo "== hook v3 ran =="
  echo "when=$(date)"
  echo "id=$(id)"
  echo "boot_id=$(cat /proc/sys/kernel/random/boot_id)"
  echo "enforce=$(getenforce)"
  echo "seccomp=$(grep -m1 Seccomp /proc/self/status)"
  echo "capeff=$(grep -m1 CapEff /proc/self/status)"
} >"$M" 2>&1
chmod 666 "$M" 2>/dev/null
chown 0:0 "$M" 2>/dev/null
cp "$M" /data/local/tmp/glroot_hook_ran.txt 2>/dev/null
sleep 20
exit 0
