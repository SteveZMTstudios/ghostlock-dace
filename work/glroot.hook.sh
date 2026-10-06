#!/system/bin/sh
# One-shot root hook (the payload execs this with uid 0) -- repairs the SELinux
# labels damaged by the pre-gl122 exploit.
#
# A bad label is a DISK property: it survives reboots, and overwriting the file
# in place (the payload's O_CREAT|O_TRUNC publish) keeps it -- which is why
# `su`/`glroot.info` stayed u:object_r:unlabeled:s0 while freshly created files
# came out fine.  `restorecon -R /data/local/tmp` does NOT work here (toybox
# prints "Skipping restorecon on directory(/data/local/tmp)" and relabels
# nothing), so every file must be named explicitly.
LOG=/data/local/tmp/hook.out
{
  echo "=== hook: uid=$(id -u) ctx=$(cat /proc/self/attr/current 2>/dev/null) ==="
  echo "--- unlabeled BEFORE: $(ls -laZ /data/local/tmp/ 2>/dev/null | grep -c unlabeled)"
  for f in /data/local/tmp/* /data/local/tmp/.*; do
    case "$f" in */.|*/..) continue ;; esac
    [ -e "$f" ] || continue
    ls -dZ "$f" 2>/dev/null | grep -q unlabeled && restorecon -v "$f" 2>&1
  done
  for f in /data/misc/bluedroid/*; do
    [ -e "$f" ] || continue
    ls -dZ "$f" 2>/dev/null | grep -q unlabeled && restorecon -v "$f" 2>&1
  done
  rm -f /data/misc/bluedroid/bt_config.conf.new
  echo "--- unlabeled AFTER: $(ls -laZ /data/local/tmp/ 2>/dev/null | grep -c unlabeled)"
  ls -laZ /data/local/tmp/su /data/local/tmp/glroot.sock /data/local/tmp/glroot.info 2>&1
  rm -f /data/local/tmp/glroot.hook.sh
} >"$LOG" 2>&1
