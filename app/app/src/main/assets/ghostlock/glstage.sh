#!/system/bin/sh
# glstage.sh -- stage-2.  Runs as root INSIDE the permissive window.
#
# Hooked from the payload's restore_selinux_through_root(): that helper runs
# `su -c "<cmds>"` while enforce is still 0 -- the ONLY moment in which the
# payload's root child (u:r:kernel:s0) can still exec anything.  Once enforcing
# is back that domain cannot exec `tr`, the file channel goes deaf, and every
# later step is impossible.
#
# ---------------------------------------------------------------------------
# VERIFIED RECIPE (2026-10-05 21:47, device shell window, enforce=Enforcing
# afterwards).  Every ingredient was taken from topjohnwu/Magisk v30.7 source,
# not guessed.  Session-level Magisk su works from uid 2000 and survives
# enforcing; the manager app is NOT uninstalled any more.
#
#   1. TMPFS.  /debug_ramdisk is an EMPTY DIR ON THE READ-ONLY ROOTFS, not a
#      mount, so a tmpfs is layered over it.  MAGISKTMP is that tmpfs ROOT --
#      not $MAGISKTMP/.magisk.
#        native/src/init/rootdir.cpp :: patch_ro_root()
#          tmp_dir = "/debug_ramdisk";  setup_tmp(tmp_dir); chdir(tmp_dir);
#        native/src/include/consts.rs: INTERNAL_DIR = ".magisk" (RELATIVE), so
#          MAIN_CONFIG .magisk/config | WORKERDIR .magisk/worker
#          BBPATH .magisk/busybox  | DEVICEDIR .magisk/device
#          MAIN_SOCKET .magisk/device/socket | LOG_PIPE .magisk/device/log
#
#   2. THE RUNTIME GOES ON THE TMPFS ROOT, stub.apk INCLUDED.
#        native/src/init/rootdir.cpp :: extract_files()
#          magisk.xz -> magisk | stub.xz -> stub.apk | init-ld.xz -> init-ld
#      STUB.APK IS A PER-BOOT ARTIFACT: preserve_stub_apk() READS THEN DELETES
#      it and that is the only thing that sets manager_info.trusted_cert.
#      Without it check_orig() calls the OFFICIAL manager "APK signature
#      mismatch" and uninstalls it (that is what made the app "disappear").
#
#   3. START THE DAEMON VIA --post-fs-data, NOT --daemon.
#        native/src/core/bootstages.rs :: post_fs_data()
#          line 113:  self.preserve_stub_apk();
#        native/src/init/rootdir.rs :: inject_magisk_rc() -- what init.rc gets:
#          on post-fs-data
#              exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --post-fs-data
#          on property:vold.decrypt=trigger_restart_framework
#              exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --service
#          on nonencrypted
#              exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --service
#          on property:sys.boot_completed=1
#              exec u:r:magisk:s0 0 0 -- $MAGISKTMP/magisk --boot-complete
#      `magisk --daemon` NEVER calls preserve_stub_apk -> do not use it.
#
#   4. su POLICY -- the enum is NOT the old 0=deny/1=allow.
#        native/src/core/lib.rs:  #[repr(i32)] enum SuPolicy {
#            Query = 0, Deny = 1, Allow = 2, Restrict = 3 }
#      Default is Query, which asks the manager app and fails without one.
#      until=0 means "never expires".
# ---------------------------------------------------------------------------
LOG=/data/local/tmp/glstage.log
exec >>"$LOG" 2>&1
echo "===================== glstage $(date) ====================="

# ---------------------------------------------------- 0. run-once guards
# A guard that reports success while the work is still IN FLIGHT is a bug: the
# caller in the root script (main.c, restore_selinux_through_root) runs
# `timeout 75 sh glstage.sh`, logs rc to gl.out, and then flips enforce back to
# 1 UNCONDITIONALLY.  So a skipped invocation = "the bring-up is done" from the
# caller's point of view.
#
# Measured 2026-10-13 23:24 (shot perm1, KEEP_PERMISSIVE=0):
#   invocation #1 took the lock and was still inside magisk-enable.sh
#   (magisk-handoff.log stops at "[pts] devpts", no [done]);
#   invocation #2 hit the lock guard, printed "[skip] another stage invocation
#   holds the lock", exited 0 -- and its caller set enforce=1 right there.
#   Result: no [done], no magiskd, "NO root channel reachable".
# With KEEP_PERMISSIVE=1 the same race only wrote enforce=0 back, which is why it
# stayed invisible for a week.
#
# Both guards therefore WAIT for any in-flight holder (bounded, so a hung holder
# cannot pin this process past the caller's own `timeout 75`).
WAIT_MAX=90
wait_for_lock_free() {
  i=0
  while [ -d /data/local/tmp/.glstage_lock ] && [ "$i" -lt "$WAIT_MAX" ]; do
    sleep 1; i=$((i+1))
  done
  echo "[wait] lock free after ${i}s (still_held=$([ -d /data/local/tmp/.glstage_lock ] && echo yes || echo no))"
}
if [ -f /data/local/tmp/.glstage_done ]; then
  # .glstage_done is written at OWNERSHIP time, not at completion, so its
  # presence does not mean the bring-up finished -- drain any holder first.
  wait_for_lock_free
  echo "[skip] already ran this boot -- exiting"; exit 0
fi
if ! mkdir /data/local/tmp/.glstage_lock 2>/dev/null; then
  wait_for_lock_free
  echo "[skip] another stage invocation holds the lock"; exit 0
fi
echo ok >/data/local/tmp/.glstage_done
probe=$(/system/bin/uname -r 2>&1); prc=$?
echo "[env] uid=$(id -u) attr=$(cat /proc/self/attr/current 2>/dev/null) enforce=$(getenforce) checkreqprot=$(cat /sys/fs/selinux/checkreqprot 2>/dev/null)"
echo "[env] kernel=[$probe] uname_rc=$prc"
# BFU hides CE storage and can make the package manager unable to read an APK's
# signing block, so a measurement without this field is not comparable.
echo "[env] ce_available=$(getprop sys.user.0.ce_available) user_state=$(dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1)"

TOOL=/data/local/tmp/magisk_from_app.sh
MAGISKBIN=${MAGISKBIN:-/data/adb/magisk}
MB="$MAGISKBIN/magisk"
MT=/debug_ramdisk                 # MAGISKTMP -- the tmpfs root itself
SOCKDIR="$MT/.magisk"

# ============================================ 1. magisk tmpfs + INTLROOT
# Faithful to native/src/init/mount.cpp :: MagiskInit::setup_tmp():
#   xmkdir(INTLROOT, 0711); xmkdir(DEVICEDIR, 0711); xmkdir(WORKERDIR, 0);
#   cp_afc(".backup/.magisk", MAIN_CONFIG);
#   for (applet_names) xsymlink("./magisk", name);
#   xmount("magisk", WORKERDIR, "tmpfs", 0, "mode=755");   <-- REQUIRED
#   xmount("devpts", SHELLPTS, "devpts", MS_NOSUID|MS_NOEXEC, "newinstance");
echo "---- magisk tmpfs ----"
grep -q " $MT " /proc/mounts || { mount -t tmpfs -o mode=755 tmpfs "$MT" 2>&1; echo "[tmpfs] mount rc=$?"; }
chmod 755 "$MT" 2>/dev/null
# A stray FILE named .magisk/busybox shadows the directory magiskd wants:
#   open '$MAGISKTMP/.magisk/busybox/busybox': Not a directory
[ -f "$SOCKDIR/busybox" ] && { rm -f "$SOCKDIR/busybox"; echo "[tmpfs] removed stray .magisk/busybox file"; }
mkdir -p "$SOCKDIR" "$SOCKDIR/device" "$SOCKDIR/busybox" "$SOCKDIR/rootdir" "$SOCKDIR/pts" "$SOCKDIR/worker"
chmod 711 "$SOCKDIR" "$SOCKDIR/device" 2>/dev/null
cat >"$SOCKDIR/config" 2>/dev/null <<'CONF'
KEEPVERITY=true
KEEPFORCEENCRYPT=true
RECOVERYMODE=false
VENDORBOOT=true
CONF
# WORKERDIR must be a REAL MOUNT.  magiskd builds the magic-mount tree inside it
# and applies it with bind mounts; without the mount, set_mount_private() fails
# with EINVAL and the applier degrades to COPYING -- a copy has a different inode,
# and daemon.rs::is_client() (which compares /proc/<pid>/exe dev/ino against the
# daemon's own) then answers ACCESS_DENIED to every client.  That is exactly the
# "Accessed denied" + SIGILL users saw from /product/bin/su.
if ! grep -q " $SOCKDIR/worker " /proc/mounts; then
  mount -t tmpfs -o mode=755 magisk "$SOCKDIR/worker" 2>&1; echo "[worker] mount rc=$?"
fi
if [ -e /dev/pts/ptmx ] && ! grep -q " $SOCKDIR/pts " /proc/mounts; then
  mount -t devpts -o nosuid,noexec,newinstance devpts "$SOCKDIR/pts" 2>&1; echo "[pts] devpts rc=$?"
fi
# PREINIT block device.  Without it the Magisk app runs
#   Shell.cmd("env_check <ver> <code>")   (HomeViewModel.ensureEnv)
# and scripts/app_functions.sh :: env_check returns 2 for code >= 25210 because
# [ -b "$MAGISKTMP/.magisk/device/preinit" ] is false -- which is the app's
# EnvFixDialog code 2, i.e. the "Requires additional setup" the user saw.
# native/src/init/mount.cpp does xmknod(PREINITDEV, S_IFBLK|0600, find_block(...)).
# The partition comes from mount.rs :: find_preinit_device(); major:minor MUST be
# mountinfo field 3 (that is what setup_preinit_dir compares).  Only /cache or
# /data can ever be chosen here, and magiskd only mkdirs inside it.
PDEV="$SOCKDIR/device/preinit"
PPART=$(MAGISKTMP="$MT" "$MB" --preinit-device 2>/dev/null); PPART=${PPART:-cache}
case "$PPART" in persist) PMNT=/mnt/vendor/persist ;; *) PMNT=/$PPART ;; esac
PMM=$(awk -v t="$PMNT" '$5==t{print $3; exit}' /proc/self/mountinfo 2>/dev/null)
if [ -n "$PMM" ]; then
  rm -f "$PDEV" 2>/dev/null
  mknod "$PDEV" b "${PMM%%:*}" "${PMM##*:}" 2>&1; echo "[preinit] mknod b ${PMM%%:*}:${PMM##*:} (partition=$PPART) rc=$?"
  chmod 600 "$PDEV" 2>/dev/null
  chcon u:object_r:magisk_file:s0 "$PDEV" 2>/dev/null
else
  echo "[preinit] no rw mount for '$PPART' -- the app will ask for a full env fix"
fi
echo "[tmpfs] $(grep " $MT " /proc/mounts | head -1)"
echo "[worker] $(grep " $SOCKDIR/worker " /proc/mounts | head -1)"

# ==================================================== 2. deploy (delegated)
# --protect-boot is the anti-brick step and runs first inside the tool, so
# nothing after it can make a wrong write possible.
if [ -x "$TOOL" ]; then
  echo "---- magisk_from_app.sh --protect-boot --apply-policy ----"
  MAGISKBIN="$MAGISKBIN" GHOSTLOCK_STATUS_FILE=/data/local/tmp/glstage.status \
    /system/bin/sh "$TOOL" --protect-boot --apply-policy
  echo "[deploy] rc=$?"
else
  echo "[!] $TOOL missing -- cannot deploy"
fi

# ------------------------------------------------ 2b. judge the protection
b_ro=$(blockdev --getro /dev/block/by-name/boot 2>/dev/null)
i_ro=$(blockdev --getro /dev/block/by-name/init_boot 2>/dev/null)
echo "[protect] boot=$b_ro init_boot=$i_ro vbmeta=$(blockdev --getro /dev/block/by-name/vbmeta 2>/dev/null) dtbo=$(blockdev --getro /dev/block/by-name/dtbo 2>/dev/null) recovery=$(blockdev --getro /dev/block/by-name/recovery 2>/dev/null)"
[ "$b_ro" = "1" ] && [ "$i_ro" = "1" ] \
  && echo "[protect] VERDICT: boot+init_boot read-only at the block layer -- a mis-click on Install/Uninstall fails with EPERM" \
  || echo "[protect] VERDICT: FAILED (boot=$b_ro init_boot=$i_ro)"
echo "[protect] control(must all be 0): userdata=$(blockdev --getro /dev/block/by-name/userdata 2>/dev/null) persist=$(blockdev --getro /dev/block/by-name/persist 2>/dev/null) cache=$(blockdev --getro /dev/block/by-name/cache 2>/dev/null) metadata=$(blockdev --getro /dev/block/by-name/metadata 2>/dev/null)"

# ============================ 3. runtime onto the tmpfs ROOT (extract_files)
echo "---- lay the runtime on $MT ----"
# Report only: this script does NOT install the manager.  The manager is
# installed on the hit, by the host, in work/magisk-up.sh -- and it STAYS now
# that stub.apk is in place.
ap=$(pm path com.topjohnwu.magisk 2>/dev/null)
echo "[apk] pm path -> [$ap]"
[ -n "$ap" ] || echo "[apk] manager absent -- su will be refused until work/magisk-up.sh installs it"

runcon u:r:magisk:s0 /system/bin/true 2>&1; echo "[domain] runcon rc=$?"

for f in magisk magisk32 magiskpolicy magiskinit busybox init-ld stub.apk util_functions.sh; do
  [ -f "$MAGISKBIN/$f" ] && cp -f "$MAGISKBIN/$f" "$MT/$f" 2>/dev/null
done
chmod 755 "$MT"/magisk "$MT"/magisk32 "$MT"/magiskpolicy "$MT"/magiskinit "$MT"/busybox "$MT"/init-ld 2>/dev/null
chmod 644 "$MT"/stub.apk "$MT"/util_functions.sh 2>/dev/null
[ -f "$MAGISKBIN/busybox" ] && cp -f "$MAGISKBIN/busybox" "$SOCKDIR/busybox/busybox" 2>/dev/null
# Applet symlinks (setup_tmp).  RELATIVE on purpose: a symlink keeps the daemon's
# inode, so is_client() accepts the caller.  This is how `su` reaches PATH.
ln -sf ./magisk       "$MT/su"
ln -sf ./magisk       "$MT/resetprop"
ln -sf ./magiskpolicy "$MT/supolicy"
for f in "$MT"/*; do chcon u:object_r:magisk_file:s0 "$f" 2>/dev/null; done
chcon u:object_r:magisk_file:s0 "$SOCKDIR/busybox/busybox" 2>/dev/null
chmod 600 /data/adb/magisk.db 2>/dev/null
echo "[tmpfs] root: $(ls "$MT" 2>&1 | tr '\n' ' ')"
echo "[tmpfs] stub.apk staged: $([ -f "$MT/stub.apk" ] && echo YES || echo NO) -- it MUST be present before the daemon starts"

# ============================ 4. start magiskd the way init.rc does
for p in $(ps -A -o PID,NAME 2>/dev/null | grep -i magiskd | awk '{print $1}'); do kill -9 "$p" 2>/dev/null; done
sleep 1
rm -f "$SOCKDIR/device/socket" "$SOCKDIR/device/log" 2>/dev/null
# Clear ONLY magisk's own tmpfs overlays under a bin dir.  /product/bin itself is
# on dm-8 -- with the bootloader locked, writing there is a PERMANENT brick, so
# nothing here may ever touch a dm-* mount.
for p in $(grep -E "^tmpfs /product/bin|^tmpfs /system/bin" /proc/mounts | awk '{print $2}' | sort -r); do
  umount -l "$p" 2>/dev/null && echo "[clean] unmounted magisk overlay $p"
done
# Safe mode (bootstages.rs:134-148): triggers when the counter read BEFORE the
# increment is >= 2, and it disables modules AND flips zygisk off.  We restart the
# daemon often, so pin both before every start; --post-fs-data must ALWAYS be
# followed by --boot-complete (that is what zeroes the counter).
MAGISKTMP="$MT" "$MB" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('bootloop',0);" 2>/dev/null
MAGISKTMP="$MT" "$MB" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('zygisk',1);" 2>/dev/null
logcat -b all -c 2>/dev/null
# --post-fs-data is the entry point init.rc uses AND the only one that runs
# preserve_stub_apk().  It forks the daemon itself.
o=$(MAGISKTMP="$MT" timeout 90 runcon u:r:magisk:s0 "$MT/magisk" --post-fs-data 2>&1)
echo "[stage --post-fs-data] rc=$? out=[$o]"
sleep 3
echo "[magiskd] $(ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr '\n' '|')"
echo "[magiskd] -v=$(MAGISKTMP=$MT "$MB" -v 2>&1)"
echo "[magiskd] /cache/magisk.log: $(tail -3 /cache/magisk.log 2>&1 | tr '\n' '|')"
echo "[magiskd] stub.apk now: $([ -f "$MT/stub.apk" ] && echo STILL_THERE_unexpected || echo CONSUMED_preserve_stub_apk_RAN)"
if logcat -b all -d 2>/dev/null | grep -q pm_uninstall; then
  echo "[magiskd] VERDICT: magiskd uninstalled the manager -- stub/layout fix did not take"
else
  echo "[magiskd] VERDICT: no pm_uninstall -- the manager survived"
fi

# ============================ 5. the remaining boot stages
for st in --service --boot-complete; do
  o=$(MAGISKTMP="$MT" "$MB" "$st" 2>&1); echo "[stage $st] rc=$? out=[$(echo "$o" | tail -2 | tr '\n' '|')]"
done

# ============================ 6. su policy
# native/src/core/lib.rs:  SuPolicy { Query=0, Deny=1, Allow=2, Restrict=3 }
# NOT the old 0=deny/1=allow.  until=0 == never expires.
echo "---- su policy ----"
MAGISKTMP="$MT" "$MB" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES (2000,2,0,1,1);" 2>&1
AU=$(dumpsys package com.topjohnwu.magisk 2>/dev/null | sed -n 's/.*userId=//p' | head -1)
[ -n "$AU" ] && MAGISKTMP="$MT" "$MB" --sqlite "INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES ($AU,2,0,1,1);" 2>&1
MAGISKTMP="$MT" "$MB" --sqlite "INSERT OR REPLACE INTO settings (key,value) VALUES ('root_access',3);" 2>&1
echo "[su] policies: $(MAGISKTMP=$MT "$MB" --sqlite 'SELECT uid,policy,until FROM policies;' 2>&1 | tr '\n' ' ')"
echo "[su] manager uid=$AU   legend Query=0 Deny=1 Allow=2 Restrict=3"
sleep 4   # the daemon caches SuInfo for 3 s
o=$(MAGISKTMP="$MT" timeout 10 "$MB" su -c 'id' 2>&1); echo "[su as root-caller] rc=$? out=[$o]"
# THE verdict for "su on PATH": the magic-mounted copy must share the daemon's inode
echo "[su] magic mount inodes (must MATCH): $MT/magisk=$(stat -c %i "$MT/magisk" 2>/dev/null) /product/bin/magisk=$(stat -c %i /product/bin/magisk 2>/dev/null)"
o=$(timeout 15 su -c 'id' 2>&1); echo "[su from PATH] rc=$? out=[$o]"
echo "[su] uid 2000 is also exercised from the host: MAGISKTMP=$MT $MT/magisk su -c id"
echo "===================== glstage done ====================="
