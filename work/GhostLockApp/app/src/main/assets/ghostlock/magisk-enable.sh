#!/system/bin/sh
# dev-magisk-enable.sh -- put Magisk into a working session-level state on a device
# where Magisk was NEVER boot-integrated, starting from a root window.
#
# This is a faithful runtime re-creation of TWO source functions.  Read them:
#
#   native/src/init/mount.cpp :: MagiskInit::setup_tmp(path)
#       chdir("/data");
#       xmkdir(INTLROOT, 0711);  xmkdir(DEVICEDIR, 0711);  xmkdir(WORKERDIR, 0);
#       cp_afc(".backup/.magisk", MAIN_CONFIG);
#       for (applet_names) xsymlink("./magisk", name);      // su -> ./magisk
#       xsymlink("./magiskpolicy", "supolicy");
#       xmount(".", path, nullptr, MS_BIND, nullptr);
#       xmount("magisk", WORKERDIR, "tmpfs", 0, "mode=755");   // ★ WORKERDIR IS A MOUNT
#       xmount("devpts", SHELLPTS, "devpts", MS_NOSUID|MS_NOEXEC, "newinstance");
#
#   native/src/init/rootdir.cpp :: patch_ro_root()
#       tmp_dir = "/debug_ramdisk";  extract_files() -> magisk, stub.apk, init-ld
#
# WHY EVERY PIECE MATTERS
#   * WORKERDIR must be a real tmpfs mount.  magiskd builds the magic-mount tree
#     inside it and applies it with bind mounts; if it is not a mount,
#     set_mount_private() fails with EINVAL and the applier degrades to COPYING.
#     A copy has a different inode, and the daemon's own client check
#     (native/src/core/daemon.rs :: is_client, comparing /proc/<pid>/exe dev/ino
#     with its own) then rejects every client with `Accessed denied`
#     (RespondCode::ACCESS_DENIED).  That is exactly why /product/bin/su, which is
#     the magic-mounted copy, answered "Accessed denied" + SIGILL.
#   * the applet symlinks (su -> ./magisk) are how `su` is exposed on PATH; being
#     SYMLINKS they keep the daemon's inode, so is_client passes.
#   * stub.apk is consumed by preserve_stub_apk(), which only runs on the
#     --post-fs-data path (native/src/core/bootstages.rs:113).  Re-lay it every time.
#   * su policy: native/src/core/lib.rs  #[repr(i32)] enum SuPolicy {
#         Query = 0, Deny = 1, Allow = 2, Restrict = 3 }
#     Allow is 2 -- NOT the old 0=deny/1=allow.  until=0 means never expires.
# The runtime the shim (magisk.sh) assembled lands in GHOSTLOCK_MAGISK_HOME; default
# is the standard /data/adb/magisk.  Parameterised so the same verified recipe works
# from both the shell route and the app-domain route.
SRC=${GHOSTLOCK_MAGISK_HOME:-/data/adb/magisk}
M=$SRC/magisk

# MAGISKTMP: ask the binary, do not assume.
#
# Every `--sqlite` below is resolved against this path, so a wrong value writes the
# su rows into nothing and the only symptom is "su denied" -- no error anywhere.
# /debug_ramdisk is what v26..v30 use; older builds and some forks use /sbin, and a
# later one can move again.  `magisk --path` is the binary's own answer (v25+), and
# /debug_ramdisk stays as the fallback only for a build that does not know --path.
# Bounded: `--path` asks the daemon on some builds, and a daemon that is not up
# yet would turn this into the second way to hang the whole hand-off.  An empty
# answer falls through to the documented default below.
MT=$(timeout 5 "$M" --path 2>/dev/null | head -1)
case "$MT" in
  /*) : ;;
  *)  MT=/debug_ramdisk ;;
esac
AT="$MT/.magisk"

# ------------------------------------------------- 0. su policy, schema-adaptive
#
# Magisk's `policies` table has gained columns across versions (v26 -> v27 added
# `notification`), and a fixed column list is therefore a version assumption: the
# statement fails with "no such column" on any other schema, and a failed INSERT
# is invisible from the app's side -- su is simply denied and the home screen says
# 未越野 for a session that answers `su` from a shell.
#
# So: try the full row, fall back to the minimal one every version has, and SAY
# which form was used.  Allow = 2 (SuPolicy::Allow), until = 0 (never expires).
supol() {
  _rc=0
  for _u in "$@"; do
    case "$_u" in
      ''|*[!0-9]*) echo "[su] skip non-numeric uid '$_u'"; continue ;;
    esac
    if MAGISKTMP=$MT "$M" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES ($_u,2,0,1,1);" >/dev/null 2>&1; then
      echo "[su] uid=$_u Allow=2 (full schema)"
    elif MAGISKTMP=$MT "$M" --sqlite "INSERT OR REPLACE INTO policies (uid,policy) VALUES ($_u,2);" >/dev/null 2>&1; then
      echo "[su] uid=$_u Allow=2 (minimal schema: no until/logging/notification)"
    else
      echo "[su] uid=$_u FAILED on both schemas -- su will be denied for it"
      _rc=1
    fi
  done
  return $_rc
}

# `--policy <uid>...` writes rows and exits.  The app-domain route knows the
# manager/app uids from the app side and must not re-run the whole bring-up; before
# this mode existed that route carried its own copy of the INSERT, i.e. two places
# to update for every Magisk version.
if [ "${1:-}" = "--policy" ]; then
  shift
  grep -q " $MT " /proc/mounts || mount -t tmpfs -o mode=755 tmpfs "$MT" 2>/dev/null
  supol "$@"
  exit $?
fi

echo "[env] enforce=$(getenforce) uid=$(id -u) attr=$(cat /proc/self/attr/current 2>/dev/null)"
echo "[env] ce=$(getprop sys.user.0.ce_available) user=$(dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1)"

# ------------------------------------------------- 1. the tmpfs itself
grep -q " $MT " /proc/mounts || { mount -t tmpfs -o mode=755 tmpfs "$MT" 2>&1; echo "[tmpfs] mount rc=$?"; }
chmod 755 "$MT" 2>/dev/null

# ------------------------------------------------- 2. INTLROOT scaffolding (setup_tmp)
[ -f "$AT/busybox" ] && { rm -f "$AT/busybox"; echo "[layout] removed stray .magisk/busybox FILE"; }
mkdir -p "$AT" "$AT/device" "$AT/busybox" "$AT/rootdir" "$AT/pts" "$AT/worker"
chmod 711 "$AT" "$AT/device" 2>/dev/null

# .magisk/config -- what setup_tmp copies out of the ramdisk's .backup/.magisk.
# Deliberately omits SHA1 and PREINITDEVICE: both exist to let `magisk --restore`
# or preinit storage pick a device, and we are not mounting anything.
cat >"$AT/config" 2>/dev/null <<EOF
KEEPVERITY=true
KEEPFORCEENCRYPT=true
RECOVERYMODE=false
VENDORBOOT=true
EOF
echo "[layout] config: $(tr '\n' ' ' <"$AT/config" 2>/dev/null)"

# ---- PREINIT block device (what magiskinit makes, and the app checks for) ----
# scripts/app_functions.sh :: env_check returns 2 when, for versionCode >= 25210,
#   [ -b "$MAGISKTMP/.magisk/device/preinit" ]  is false
# and code 2 is the app's EnvFixDialog branch that says
# "Requires additional setup" (env_fix_title) -> "full fix".  That is the message
# shown on this device before this node existed.
# native/src/init/mount.cpp :: mount_preinit_dir() does
#     auto dev = find_block(preinit_dev);  xmknod(PREINITDEV, S_IFBLK|0600, dev);
# native/src/core/mount.rs :: find_preinit_device() picks Data/Cache/Klogdump/
# Metadata/Persist in that order, taking /data ONLY for EncryptType::None|File.
# This device reports ro.crypto.type=file AND ro.crypto.metadata.enabled=true,
# i.e. EncryptType::Metadata, so /data is EXCLUDED and the answer is `cache`
# (cross-checked with `magisk --preinit-device` -> "cache").
# SAFETY: the node lives in our own tmpfs; nothing writes a partition.
# magiskd then only creates a small directory inside /cache (/cache/magisk).
# The major:minor MUST come from /proc/self/mountinfo field 3 -- that is exactly
# what setup_preinit_dir() compares (info.root=="/" && info.device==preinit_dev).
# `stat` on the by-name symlink yields 0:0 and produces a useless node.
PDEV="$AT/device/preinit"
PPART=$(MAGISKTMP=$MT "$M" --preinit-device 2>/dev/null)
PPART=${PPART:-cache}
PMNT=/$PPART
case "$PPART" in
  persist) PMNT=/mnt/vendor/persist ;;
esac
PMM=$(awk -v t="$PMNT" '$5==t{print $3; exit}' /proc/self/mountinfo 2>/dev/null)
if [ -n "$PMM" ]; then
  rm -f "$PDEV" 2>/dev/null
  mknod "$PDEV" b "${PMM%%:*}" "${PMM##*:}" 2>&1; echo "[preinit] mknod $PDEV b ${PMM%%:*}:${PMM##*:} (partition=$PPART) rc=$?"
  chmod 600 "$PDEV" 2>/dev/null
  chcon u:object_r:magisk_file:s0 "$PDEV" 2>/dev/null
else
  echo "[preinit] no rw mount for partition '$PPART' at $PMNT -- the app will ask for a full env fix"
fi

# ------------------------------------------------- 3. runtime on the tmpfs ROOT
for f in magisk stub.apk init-ld magiskpolicy busybox magiskinit util_functions.sh; do
  [ -f "$SRC/$f" ] && cp -f "$SRC/$f" "$MT/$f" 2>/dev/null
done
chmod 755 "$MT"/magisk "$MT"/magiskpolicy "$MT"/busybox "$MT"/magiskinit "$MT"/init-ld 2>/dev/null
chmod 644 "$MT"/stub.apk "$MT"/util_functions.sh 2>/dev/null
cp -f "$SRC/busybox" "$AT/busybox/busybox" 2>/dev/null

# ------------------------------------------------- 4. applet symlinks (setup_tmp)
# These are RELATIVE on purpose: identical inode to /debug_ramdisk/magisk.
ln -sf ./magisk       "$MT/su"
ln -sf ./magisk       "$MT/resetprop"
ln -sf ./magiskpolicy "$MT/supolicy"
for f in "$MT"/*; do chcon u:object_r:magisk_file:s0 "$f" 2>/dev/null; done
chcon u:object_r:magisk_file:s0 "$AT/busybox/busybox" 2>/dev/null
echo "[layout] tmpfs root: $(ls "$MT" 2>&1 | tr '\n' ' ')"
echo "[layout] stub.apk staged: $([ -f "$MT/stub.apk" ] && echo YES || echo NO)"
echo "[layout] su inode: $(stat -c %i "$MT/magisk" 2>/dev/null) (magisk) / $(stat -c %i "$MT/su" 2>/dev/null) (su symlink -> same expected)"

# ------------------------------------------------- 5. WORKER tmpfs (the fix)
if ! grep -q " $AT/worker " /proc/mounts; then
  mount -t tmpfs -o mode=755 magisk "$AT/worker" 2>&1; echo "[worker] mount rc=$?"
fi
echo "[worker] $(grep " $AT/worker " /proc/mounts | head -1)"

# ------------------------------------------------- 6. isolated devpts for the pty root shell
if [ -e /dev/pts/ptmx ] && ! grep -q " $AT/pts " /proc/mounts; then
  mount -t devpts -o nosuid,noexec,newinstance devpts "$AT/pts" 2>&1; echo "[pts] devpts rc=$?"
fi
echo "[pts] $(grep " $AT/pts " /proc/mounts | head -1)"

# ------------------------------------------------- 7. restart magiskd
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$AT/device/socket" "$AT/device/log" 2>/dev/null

# Clear ONLY magisk's own tmpfs overlays under a bin dir (a stale one shadowed
# the new tree).  /product/bin itself is on dm-8 and is left strictly alone --
# with the bootloader locked, writing there would be a permanent brick.
for p in $(grep -E "^tmpfs /product/bin|^tmpfs /system/bin" /proc/mounts | awk '{print $2}' | sort -r); do
  umount -l "$p" 2>/dev/null && echo "[clean] unmounted magisk overlay $p"
done

# Safe mode (native/src/core/bootstages.rs:134-148) triggers when the counter
# read BEFORE incrementing is >= 2, and it disables modules AND turns zygisk off.
# We restart the daemon often, so pin both down before every start.
MAGISKTMP=$MT "$M" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('bootloop',0);" 2>/dev/null
MAGISKTMP=$MT "$M" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('zygisk',1);" 2>/dev/null
echo "--- MARKER enable $(date +%H:%M:%S) ---" >>/cache/magisk.log 2>&1

# --post-fs-data is the entry point init.rc uses AND the only one that runs
# preserve_stub_apk().  It forks the daemon itself.
o=$(MAGISKTMP="$MT" timeout 90 runcon u:r:magisk:s0 "$MT/magisk" --post-fs-data 2>&1); echo "[stage --post-fs-data] rc=$? out=[$o]"
sleep 4
echo "[magiskd] $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr '\n' '|')"
echo "[magiskd] -v=$(MAGISKTMP=$MT "$M" -v 2>&1)"
echo "[magiskd] stub.apk: $([ -f "$MT/stub.apk" ] && echo STILL_THERE_unexpected || echo CONSUMED_ok)"
for st in --service --boot-complete; do
  o=$(MAGISKTMP="$MT" "$M" "$st" 2>&1); echo "[stage $st] rc=$? out=[$(echo "$o" | tail -2 | tr '\n' '|')]"
done

# ------------------------------------------------- 8. su policy (Allow = 2)
AU=$(dumpsys package com.topjohnwu.magisk 2>/dev/null | sed -n 's/.*userId=//p' | head -1)
# The app-domain route's su caller is the GhostLock app itself, whose uid the shim
# passes down; the shell route is covered by the uid-2000 row.
SUU=${GHOSTLOCK_MAGISK_SU_UID:-}
supol 2000 ${AU:-} ${SUU:-}
MAGISKTMP=$MT "$M" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('root_access',3);" 2>&1
echo "[su] policies: $(MAGISKTMP=$MT "$M" --sqlite 'SELECT uid,policy,until FROM policies;' 2>&1 | tr '\n' ' ')"
echo "[su] manager uid=$AU   legend Query=0 Deny=1 Allow=2 Restrict=3"

# ------------------------------------------------- 9. the verdict
echo "== verdict: magic mount inodes (must MATCH for is_client) =="
echo "   $MT/magisk        ino=$(stat -c %i "$MT/magisk" 2>/dev/null)"
echo "   /product/bin/magisk ino=$(stat -c %i /product/bin/magisk 2>/dev/null)"
echo "   /product/bin/su     ino=$(stat -c %i /product/bin/su 2>/dev/null)"
o=$(MAGISKTMP=$MT timeout 10 "$M" su -c 'id' 2>&1); echo "[su root-caller] rc=$? out=[$o]"
echo "== verdict: bare 'su' from PATH (the vendor stub used to win here) =="
o=$(timeout 15 su -c 'id' 2>&1); echo "   su -c id -> rc=$? out=[$o]"
echo "[done]"
