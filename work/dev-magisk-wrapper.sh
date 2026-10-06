#!/system/bin/sh
# /data/local/tmp/magisk -- the executable the payload's root script looks for
# FIRST (`MAGISK_BIN="$HOME_DIR/magisk"`, main.c do_handoff()).
#
# It exists so that the two things Magisk needs happen IN THE PERMISSIVE WINDOW,
# while the root script still has a usable domain:
#
#   1. `magiskpolicy --magisk --live`  -> installs the `magisk`/`magiskd`/`su`
#      SELinux rules into the LIVE policy.  Without this there is no magisk
#      domain at all, so magiskd cannot run and `su` cannot be served once
#      enforcing comes back.  (tools/magisk_from_app.sh says the same thing.)
#   2. `magisk --daemon`               -> start magiskd.
#
# The runtime itself is assembled FROM THE USER'S INSTALLED MAGISK by
# tools/magisk_from_app.sh (official / Alpha / Lite all supported); nothing is
# downloaded and the installed APK is never modified.
#
# Only /data is touched.  No partition writes, no persist writes.
D=/data/local/tmp/glm2
L=/data/local/tmp/glm-handoff.log

echo "=== magisk wrapper $(date) argv=[$*] uid=$(id -u) ctx=$(cat /proc/self/attr/current 2>/dev/null) enforce=$(getenforce 2>/dev/null) ===" >>"$L"

case "$1" in
  --daemon)
    echo "[*] magiskpolicy --magisk --live" >>"$L"
    "$D/magiskpolicy" --magisk --live >>"$L" 2>&1
    echo "[*] magiskpolicy rc=$?" >>"$L"
    ;;
esac

exec "$D/magisk" "$@" >>"$L" 2>&1
