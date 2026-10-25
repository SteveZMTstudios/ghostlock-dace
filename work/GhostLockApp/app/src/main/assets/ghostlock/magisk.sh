#!/system/bin/sh
# magisk.sh -- installed by GhostLock as $HOME_DIR/magisk
#
# WHY THIS FILE EXISTS
#   The payload's post-root script (.ghostlock_root.sh, built into the runner)
#   resolves its Magisk binary as, in order:
#       "$HOME_DIR/magisk"   <- THIS FILE
#       find /data/adb/magisk /data/local/tmp -maxdepth 1 -name magisk -type f
#   so putting a shim at $HOME_DIR/magisk is the seam the payload itself
#   documents, and it needs no change to the (verified) runner binary.
#
#   On its first call the shim ASSEMBLES the Magisk runtime from the Magisk app
#   the user installed -- the user's signed APK is read, never modified -- and
#   only then forwards to the real binary.  Every later call (the payload polls
#   `magisk -V` for up to 5 s) is a cheap version check, so the assembly happens
#   exactly once per jailbreak.
#
# ORDER MATTERS: the payload calls us from do_handoff(), which runs AFTER its
# own load_policy fixup and BEFORE the enforce=1 restore.  That is the only
# window in which magiskpolicy --magisk --live can load (we are still
# permissive, and the policy we patch is the post-fixup one).
set -u

SELF="$0"
case "$SELF" in
  /*) HD=${SELF%/*} ;;
  *)  HD=$(cd "$(dirname "$SELF")" 2>/dev/null && pwd) || HD="." ;;
esac
[ -n "$HD" ] || HD="."
H=${GHOSTLOCK_MAGISK_HOME:-/data/adb/magisk}
ASM=${GHOSTLOCK_MAGISK_ASSEMBLER:-$HD/magisk_from_app.sh}
PKG=${GHOSTLOCK_MAGISK_FROM_APP:-}
# Optional: assemble from a specific APK FILE instead of asking PackageManager
# for $PKG's path.  Used by the on-device rehearsal (no manager installed, or a
# build the user handed us as a file) and as a debug override.
APKOVR=${GHOSTLOCK_MAGISK_APK:-}
BUNDLE=${GHOSTLOCK_MAGISK_BUNDLE:-}
ST=${GHOSTLOCK_STATUS_FILE:-}
LOG=${GHOSTLOCK_MAGISK_SHIM_LOG:-$HD/magisk-shim.log}

# Which file is the runtime?  Modern builds ship one `magisk`; the 25.x-era
# layout (vvb2060 lite) ships `magisk32`/`magisk64` and has no `magisk` at all.
# The assembler records its answer in $H/.ghostlock_bin and also symlinks
# `magisk`, but neither is trusted blindly -- a stale marker or symlink from a
# different build would send us at the wrong binary.
resolve_real() {
  if [ -s "$H/.ghostlock_bin" ]; then
    n=$(cat "$H/.ghostlock_bin" 2>/dev/null)
    if [ -n "$n" ] && [ -x "$H/$n" ]; then printf '%s' "$H/$n"; return 0; fi
  fi
  for c in magisk magisk32 magisk64; do
    if [ -x "$H/$c" ]; then printf '%s' "$H/$c"; return 0; fi
  done
  return 1
}
REAL=$(resolve_real || true)

log() { echo "[*] magisk-shim: $*" >>"$LOG" 2>/dev/null; }
st() {
  [ -n "$ST" ] || return 0
  mkdir -p "${ST%/*}" 2>/dev/null
  printf 'stage=%s\n' "$1" >>"$ST" 2>/dev/null
  [ $# -gt 1 ] && printf 'result=%s\n' "$2" >>"$ST" 2>/dev/null
  return 0
}
die() { log "$*"; st failed "$*"; exit 1; }

log "called: argv=[$*] uid=$(id -u) home=$HD magiskbin=$H real=${REAL:-<none>}"

# ---- fast path: already assembled -> forward ---------------------------------
# EXCEPT for the --daemon call: that one must run the FULL verified bring-up
# (magisk-enable.sh: /debug_ramdisk tmpfs + WORKERDIR mount + applet symlinks +
# magiskpolicy --live + --post-fs-data/--service/--boot-complete + the Allow=2 su
# policy).  A bare `exec magisk --daemon` is exactly the entry point the 2026-10-05
# milestone recorded as broken (`preserve_stub_apk` never runs -> the manager is
# uninstalled and `su` is not served).  Everything else (the payload's `-V` poll)
# is a cheap forward.
if [ "${1:-}" != "--daemon" ] && [ -n "$REAL" ] && [ -x "$REAL" ] && "$REAL" -c >/dev/null 2>&1; then
  exec "$REAL" "$@"
fi

# uid 0 in the real flow.  Anything else is a rehearsal: it is allowed only when
# the target directory is writable, which is how the assembly can be verified on
# a device without running the exploit (the assembler says so loudly, and every
# step that changes the running system is guarded below).
ROOTED=1
[ "$(id -u)" = "0" ] || ROOTED=0
if [ "$ROOTED" = "0" ]; then
  mkdir -p "$H" 2>/dev/null
  [ -d "$H" ] && [ -w "$H" ] || die "not root and $H is not writable"
  log "NOT root: rehearsal only -- assembling into $H"
fi

# ---- 1. get the runtime into $H ----------------------------------------------
if [ -n "$PKG" ]; then
  [ -f "$ASM" ] || die "assembler missing: $ASM"
  st assembling "from installed app $PKG"
  log "assembling from the installed app $PKG via $ASM"
  # The assembler reads the APK itself (pm path), picks the ABI, verifies with
  # Magisk's own env_check and writes stage=files-ok/ready to $STATUS.
  # MAGISKBIN is passed so a rehearsal lands in the overridden dir instead of
  # /data/adb/magisk, which is what makes this testable without root.
  if ! MAGISKBIN="$H" \
       MAGISK_APK="$APKOVR" \
       MAGISK_APPLY_POLICY=0 \
       MAGISK_DEPLOY_LOG="${MAGISK_DEPLOY_LOG:-$HD/magisk-deploy.log}" \
       sh "$ASM" --pkg "$PKG" \
         $([ "${GHOSTLOCK_MAGISK_PROTECT_BOOT:-0}" = "1" ] && echo --protect-boot) \
       >>"$LOG" 2>&1; then
    die "assembler failed (see ${MAGISK_DEPLOY_LOG:-$HD/magisk-deploy.log})"
  fi
elif [ -n "$BUNDLE" ] && [ -d "$BUNDLE/files" ]; then
  st assembling "from bundle $BUNDLE"
  log "deploying bundle $BUNDLE -> $H"
  mkdir -p "$H" /data/adb/modules /data/adb/post-fs-data.d /data/adb/service.d \
    || die "cannot create /data/adb/* (is /data decrypted?)"
  chmod 700 /data/adb
  cp -af "$BUNDLE/files/." "$H/" || die "bundle copy failed"
  chown -R 0:0 "$H" 2>/dev/null
  chmod -R 755 "$H" 2>/dev/null
  chmod 644 "$H"/util_functions.sh "$H"/app_functions.sh 2>/dev/null
else
  die "nothing to assemble from (no GHOSTLOCK_MAGISK_FROM_APP, no GHOSTLOCK_MAGISK_BUNDLE)"
fi

REAL=$(resolve_real || true)
[ -n "$REAL" ] || die "no executable magisk/magisk32/magisk64 at $H after assembly"

# ---- 2. optional: freeze the boot partitions (anti-brick) --------------------
# The only thing that bricks this device is a write to boot/init_boot/vbmeta/
# dtbo -- exactly what the Magisk app's Install/Uninstall does.  blockdev
# --setro is kernel-level, so it holds no matter which Magisk version or UI
# path does the writing; root can always clear it again.
if [ "${GHOSTLOCK_MAGISK_PROTECT_BOOT:-0}" = "1" ] && [ "$ROOTED" = "1" ]; then
  log "freezing boot partitions (blockdev --setro)"
  for part in boot init_boot vbmeta vbmeta_system dtbo recovery; do
    for dev in /dev/block/by-name/$part /dev/block/bootdevice/by-name/$part; do
      [ -e "$dev" ] || continue
      blockdev --setro "$dev" 2>>"$LOG" && log "  RO: $dev" || log "  FAILED: $dev"
    done
  done
  st boot-protected
fi

# ---- 3. sepolicy: magiskd cannot run without its rules -----------------------
if [ "${GHOSTLOCK_MAGISK_APPLY_POLICY:-0}" = "1" ] && [ "$ROOTED" = "1" ]; then
  log "applying live sepolicy patch: magiskpolicy --magisk --live"
  if "$H/magiskpolicy" --magisk --live >>"$LOG" 2>&1; then
    log "policy reloaded"
    st policy-ok
  else
    # Not fatal for the handoff, but the daemon will not serve su -- say so.
    log "!! magiskpolicy --live FAILED"
    st policy-failed
  fi
fi

# ---- 4. the daemon call -> full verified bring-up ----------------------------
# magisk-enable.sh is the recipe VERIFIED on this device on 2026-10-05 (session
# Magisk under Enforcing): /debug_ramdisk tmpfs + INTLROOT scaffolding + preinit
# node + runtime on the tmpfs ROOT + applet symlinks + WORKERDIR tmpfs + devpts +
# magiskpolicy --magisk --live + `--post-fs-data/--service/--boot-complete` + the
# Allow=2 su policy.  We reuse it rather than re-implement the pieces here.
EN=${GHOSTLOCK_MAGISK_ENABLE:-$HD/magisk-enable.sh}
if [ "${1:-}" = "--daemon" ] && [ "$ROOTED" = "1" ]; then
  if [ -f "$EN" ]; then
    log "daemon bring-up via $EN (verified recipe)"
    GHOSTLOCK_MAGISK_HOME="$H" sh "$EN" >>"$LOG" 2>&1
    rc=$?
    log "$EN rc=$rc"
    if ps -A -o NAME 2>/dev/null | grep magiskd >/dev/null 2>&1; then
      st daemon-ok "$EN rc=$rc"
    else
      st daemon-failed "$EN rc=$rc"
    fi
    exit "$rc"
  fi
  log "!! $EN missing; falling back to a bare \`magisk --daemon\`"
fi

# ---- 5. forward to the real binary (this is the -V poll) ---------------------
# Files created under GHOSTLOCK_HOME by a root task land with whatever label the
# creating context implies; when HOME is the app's own files dir the right type
# is the app's, so say so now, while the policy is valid and we are still
# permissive.  (The payload's own root script restorecons /data/local/tmp,
# /data/misc, /data/system -- NOT /persist, which is excluded on purpose: it
# holds factory calibration and relabelling it is irreversible.)
if [ "$ROOTED" = "1" ]; then
  restorecon -R "$HD" 2>/dev/null && log "restorecon $HD done"
fi

log "exec $REAL $*"
exec "$REAL" "$@"
