#!/system/bin/sh
# Device-side deployment of the Magisk runtime environment built by magisk_prepare.py.
# Requires root (uid 0).  Every step is logged; nothing is done silently.
#
# Order matters:
#   1. files            (fix_env equivalent: chmod 700 /data/adb, chown 0:0, 0755)
#   2. sepolicy patch   (magiskpolicy reads /sys/fs/selinux/policy, writes .../load)
#                       -- WITHOUT this there is no `magisk` domain and magiskd
#                       cannot run, let alone serve `su`
#   3. magiskd          (magisk --daemon)
#   4. boot stages      (--post-fs-data / --service / --boot-complete, driven by hand
#                       because we are not init and there is no init.rc hook)
#   5. optional zygote restart so new processes inherit the magisk mount namespace
#
# The original policy is backed up first (MAGISK_DEPLOY_DIR/policy.orig) so a
# failure can always be rolled back with:  cat policy.orig > /sys/fs/selinux/load
set -u

SRC="${1:-/data/local/tmp/magisk-bundle}"
MAGISKBIN=/data/adb/magisk
BACKUP="${MAGISK_DEPLOY_BACKUP:-/data/local/tmp/magisk-deploy-backup}"
LOG=/data/local/tmp/magisk-deploy.log
MAGISK_VER='30.7'
MAGISK_VER_CODE=30700

log() { echo "[*] $*" | tee -a "$LOG"; }
die() { echo "[!] $*" | tee -a "$LOG"; exit 1; }

[ "$(id -u)" = "0" ] || die "must run as root (got uid=$(id -u))"
log "deploy start uid=$(id -u) seccomp=$(grep Seccomp /proc/self/status 2>/dev/null | tr '\n' ' ')"

# 0. backup what we are about to touch
mkdir -p "$BACKUP"
cat /sys/fs/selinux/policy > "$BACKUP/policy.orig" 2>/dev/null \
  && log "policy backed up -> $BACKUP/policy.orig ($(wc -c < "$BACKUP/policy.orig") bytes)" \
  || log "WARNING: could not back up the current policy"
[ -d "$MAGISKBIN" ] && { tar -cf "$BACKUP/magiskbin.tar" -C /data/adb magisk 2>/dev/null \
  && log "existing $MAGISKBIN archived -> $BACKUP/magiskbin.tar"; }

# 1. files (mirrors app_functions.sh fix_env)
log "installing files"
mkdir -p "$MAGISKBIN" /data/adb/modules /data/adb/post-fs-data.d /data/adb/service.d \
  || die "cannot create /data/adb/* (is /data decrypted?)"
chmod 700 /data/adb
cp -af "$SRC/files/." "$MAGISKBIN/" || die "copy failed"
chown -R 0:0 "$MAGISKBIN"
chmod -R 755 "$MAGISKBIN"
chmod 644 "$MAGISKBIN"/util_functions.sh "$MAGISKBIN"/app_functions.sh 2>/dev/null
"$MAGISKBIN/magisk" -V >>"$LOG" 2>&1 && log "magisk -V = $("$MAGISKBIN/magisk" -V 2>/dev/null)" \
  || log "WARNING: magisk binary did not answer -V"

# 2. sepolicy patch -- probe before calling, never assume option names
log "sepolicy: probing magiskpolicy"
"$MAGISKBIN/magiskpolicy" --help >>"$LOG" 2>&1 || true
# `--live` is how the boot-time patch is applied; keep the exact rule text out of
# this script: run it interactively first and record what works (see round100).
if [ "${MAGISK_APPLY_POLICY:-0}" = "1" ]; then
  log "applying live sepolicy patch (MAGISK_APPLY_POLICY=1)"
  "$MAGISKBIN/magiskpolicy" --live >>"$LOG" 2>&1 \
    && log "policy reloaded" || log "!! policy patch failed -- rollback: cat $BACKUP/policy.orig > /sys/fs/selinux/load"
else
  log "policy patch SKIPPED (set MAGISK_APPLY_POLICY=1 to apply) -- magiskd will not start without it"
fi

# 3. daemon
if [ "${MAGISK_START_DAEMON:-0}" = "1" ]; then
  log "starting magiskd"
  "$MAGISKBIN/magisk" --daemon >>"$LOG" 2>&1; log "magisk --daemon rc=$?"
  sleep 2
  log "magiskd procs: $(ps -A -o NAME 2>/dev/null | grep -c magiskd)"
else
  log "daemon start SKIPPED (set MAGISK_START_DAEMON=1)"
fi

# 4. boot stages
if [ "${MAGISK_RUN_STAGES:-0}" = "1" ]; then
  for stage in --post-fs-data --service --boot-complete; do
    log "stage $stage"
    "$MAGISKBIN/magisk" "$stage" >>"$LOG" 2>&1; log "  rc=$?"
  done
else
  log "boot stages SKIPPED (set MAGISK_RUN_STAGES=1)"
fi

log "post-fs-data.d scripts present: $(ls /data/adb/post-fs-data.d 2>/dev/null | wc -l)"
log "deploy end; review $LOG"
