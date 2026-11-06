#!/system/bin/sh
# magisk_from_app.sh -- assemble a working Magisk runtime from the Magisk app the
# USER installed, without modifying that APK and without patching the boot image.
#
# Why this shape: the user installs the official (signed) Magisk manager, where it
# can do nothing because Magisk was never boot-integrated ("environment not
# active").  Everything we need is already inside that APK -- the 32-bit binaries
# under lib/armeabi-v7a/ and the scripts under assets/.  We copy them out with the
# SAME name mapping Magisk's own installer uses, so the result is byte-for-byte
# the layout a real install would produce:
#
#   app/core/.../tasks/MagiskInstaller.kt  (MagiskInstallImpl.extractFiles)
#       val libs = File(info.nativeLibraryDir).listFiles { _ , n ->
#           n.startsWith("lib") && n.endsWith(".so") }
#       for (lib in libs) {
#           val name = lib.name.substring(3, lib.name.length - 3)   // libX.so -> X
#           Os.symlink(lib.path, "$installDir/$name")
#       }
#       for (script in listOf("util_functions.sh","boot_patch.sh","addon.d.sh","stub.apk"))
#           context.assets.open(script).writeTo(File(installDir, script))
#       for (file in listOf("futility","kernel_data_key.vbprivk","kernel.keyblock"))
#           context.assets.open("chromeos/$file")...
#
# Two things measured on the target (2026-10-03) that shape the code:
#   * modern APKs ship extractNativeLibs=false, so <apk-dir>/lib/arm/ is EMPTY and
#     the libraries live inside base.apk -> we must unzip them (busybox is not on
#     this device, but /system/bin/unzip is).
#   * base.apk is world-readable even at 96 MB, so no root trickery is needed to
#     read it -- root is only needed to write /data/adb.
#
# Three vendor builds are supported, and they do NOT agree on the binary name:
#   official com.topjohnwu.magisk 30.7  libmagisk.so     -> magisk
#   io.github.vvb2060.magisk (alpha)    libmagisk.so     -> magisk
#   io.github.vvb2060.magisk.lite        libmagisk32.so  -> magisk32 (no `magisk`!)
# so the lib list is derived from the APK and the runtime name is resolved
# afterwards -- see step 2.
#
# Stages, in the order that matters (see round100):
#   1. files        (fix_env equivalent: chmod 700 /data/adb, chown 0:0, 0755)
#   2. sepolicy     (magiskpolicy --live)   <- without this there is no `magisk`
#                                              domain, so magiskd cannot run and
#                                              `su` cannot be served
#   3. magiskd      (magisk --daemon)
#   4. boot stages  (--post-fs-data / --service / --boot-complete) driven by hand
#   5. zygote       (optional restart so new processes inherit the new mounts and
#                    Zygisk gets loaded)
#
# Nothing in 2..5 happens unless you ask for it, so the script is safe to run just
# to inspect what it WOULD deploy.
set -u

PKG=com.topjohnwu.magisk
ABI_PREF="armeabi-v7a arm64-v8a x86 x86_64"
# Overridable so the assembly can be rehearsed without root (point it at a
# writable dir and pass --apk); the real run uses the default below.
MAGISKBIN=${MAGISKBIN:-/data/adb/magisk}
APK_OVERRIDE=${MAGISK_APK:-}
BACKUP=${MAGISK_DEPLOY_BACKUP:-/data/local/tmp/magisk-deploy-backup}
LOG=${MAGISK_DEPLOY_LOG:-/data/local/tmp/magisk-deploy.log}
STATUS=${GHOSTLOCK_STATUS_FILE:-}
APPLY_POLICY=0
START_DAEMON=0
RUN_STAGES=0
RESTART_ZYGOTE=0
PROTECT_BOOT=0
# GHOSTLOCK_MAGISK_PROTECT_BOOT=1 (the recipe's key) must be honoured HERE.
# It used to be honoured only by magisk.sh -- which the shizuku route never
# calls (magisk-shim.log stayed at 10-23 while the handoff ran
# magisk_from_app.sh + magisk-enable.sh) -- so on that route the boot freeze
# NEVER RAN and every boot partition stayed writable (blockdev --getro = 0).
# The env var and the flag are now the same thing.
[ "${GHOSTLOCK_MAGISK_PROTECT_BOOT:-0}" = "1" ] && PROTECT_BOOT=1

while [ $# -gt 0 ]; do
  case "$1" in
    --pkg)            PKG="$2"; shift 2 ;;
    --apk)            APK_OVERRIDE="$2"; shift 2 ;;
    --force)          FORCE=1; shift ;;
    --apply-policy)   APPLY_POLICY=1; shift ;;
    --daemon)         START_DAEMON=1; shift ;;
    --stages)         RUN_STAGES=1; shift ;;
    --zygote)         RESTART_ZYGOTE=1; shift ;;
    --protect-boot)   PROTECT_BOOT=1; shift ;;
    --inspect)        shift ;;                    # default behaviour anyway
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

: > "$LOG"
log() { echo "[*] $*" | tee -a "$LOG"; }
die() { echo "[!] $*" | tee -a "$LOG"; status failed "$*"; exit 1; }

# Report progress in a form the app can parse (Round101: the app cannot read
# /data/adb, so the payload writes where the app CAN read).
status() {
  [ -n "$STATUS" ] || return 0
  mkdir -p "${STATUS%/*}" 2>/dev/null
  printf 'stage=%s\n' "$1" >> "$STATUS"
  if [ $# -gt 1 ]; then printf 'result=%s\n' "$2" >> "$STATUS"; fi
}

ROOTED=1
[ "$(id -u)" = "0" ] || ROOTED=0
if [ "$ROOTED" = "0" ]; then
  # Rehearsal mode: assembling somewhere we can write proves the extraction and
  # the name mapping without touching /data/adb. Everything that needs root is
  # skipped below, and that is stated loudly.
  if mkdir -p "$MAGISKBIN" 2>/dev/null && [ -w "$MAGISKBIN" ]; then
    echo "[!] NOT root: rehearsal only -- assembling into $MAGISKBIN;" \
         "chown/chmod/policy/daemon/stages are skipped" >&2
  else
    echo "[!] must run as root (uid=$(id -u))" >&2
    exit 1
  fi
fi
log "assemble from app: pkg=$PKG uid=$(id -u) root=$ROOTED dest=$MAGISKBIN"
status deploying

# ---------------------------------------------------------------- 0. locate the app
APK="$APK_OVERRIDE"
if [ -z "$APK" ]; then
  APK=$(pm path "$PKG" 2>/dev/null | head -1 | sed 's/^package://')
fi
[ -n "$APK" ] && [ -f "$APK" ] || die "$PKG is not installed (or pm path failed)"
APKDIR=${APK%/*}
log "apk=$APK ($(stat -c %s "$APK" 2>/dev/null) bytes)"

# The APK carries its own version strings -- read them, never assume.
VERLINE=$(unzip -p "$APK" assets/util_functions.sh 2>/dev/null | grep -m1 "^MAGISK_VER=")
CODELINE=$(unzip -p "$APK" assets/util_functions.sh 2>/dev/null | grep -m1 "^MAGISK_VER_CODE=")
MAGISK_VER=${VERLINE#MAGISK_VER=}; MAGISK_VER=${MAGISK_VER#\'}; MAGISK_VER=${MAGISK_VER%\'}
MAGISK_VER_CODE=${CODELINE#MAGISK_VER_CODE=}
[ -n "$MAGISK_VER" ] || die "cannot read MAGISK_VER from the apk (is this really Magisk?)"
log "apk version: $MAGISK_VER ($MAGISK_VER_CODE)"

# --------------------------------------------------- 0. refresh decision
#
# This script is now called on EVERY hand-off, unconditionally.  The old contract
# ("assemble only when $M/magiskpolicy is missing") pinned the runtime to whatever
# had been extracted the FIRST time: after the manager was updated, downgraded or
# replaced by a fork, the stale set kept running and the new APK was never read --
# which is exactly the "Magisk updated, everything breaks" report.
#
# `magisk -c` needs no daemon and prints "<ver>:<flavour>:<build> (<code>)", so the
# APK's own MAGISK_VER is enough to decide.  `--force` overrides.
if [ -z "${FORCE:-}" ] && [ -x "$MAGISKBIN/magisk" ]; then
  HAVE=$("$MAGISKBIN/magisk" -c 2>/dev/null | tail -1)
  case "$HAVE" in
    *"$MAGISK_VER"*)
      log "runtime already at '$HAVE', apk is $MAGISK_VER -- nothing to assemble"
      exit 0
      ;;
    *)
      log "runtime mismatch: have '${HAVE:-<no answer>}', apk is $MAGISK_VER -- re-assembling"
      ;;
  esac
fi

# Pick the ABI: the first preference that actually has native libs in the APK.
# Probe for ANY lib*.so, not specifically libmagisk.so: the 25.x-era layout
# (vvb2060 lite) ships libmagisk32.so/libmagisk64.so and NO libmagisk.so, so a
# name-specific probe finds no ABI at all and the run dies with
# "the apk has no known ABI under lib/".
ABI=""
for cand in $ABI_PREF; do
  n=$(unzip -l "$APK" 2>/dev/null | grep -cE "lib/$cand/lib[A-Za-z0-9_.-]+\.so")
  if [ "$n" -gt 0 ]; then ABI=$cand; break; fi
done
[ -n "$ABI" ] || die "the apk has no known ABI under lib/"
log "abi=$ABI"

# ------------------------------------------------------------ 1. extract the files
untar_one() {  # $1 = entry inside apk, $2 = destination path
  mkdir -p "${2%/*}"
  unzip -p "$APK" "$1" > "$2" 2>/dev/null || return 1
  [ -s "$2" ] || { rm -f "$2"; return 1; }
  return 0
}

# Magisk's naming rule: libX.so -> X  (see the header comment)
#
# The list is DERIVED FROM THE APK, not hardcoded, because the same rule yields
# different names across builds -- measured 2026-10-03:
#   official 30.7 / vvb2060 alpha : libmagisk.so      -> magisk
#   vvb2060 lite (verCode 25205)  : libmagisk32.so    -> magisk32   (NO `magisk`)
#                                   libmagisk64.so    -> magisk64
# A hardcoded list would silently install a lite build with no usable "magisk"
# entry point.  Magisk's own installer just walks nativeLibraryDir for
# lib*.so, so doing the same is both simpler and future-proof.
TMP=/data/local/tmp/.mgstmp
LIBS=$(unzip -l "$APK" 2>/dev/null | grep -oE "lib/$ABI/lib[A-Za-z0-9_.-]+\.so" | sort -u)
[ -n "$LIBS" ] || die "no lib/*.so found under lib/$ABI in the apk"
for e in $LIBS; do
  b=${e##*/}; name=${b#lib}; name=${name%.so}
  [ -n "$name" ] || continue
  rm -f "$TMP.$name"
  # fast path: if this app was installed with extractNativeLibs=true the files are
  # already real files next to the apk (that is the dir Magisk's installer uses)
  if [ -f "$APKDIR/lib/${ABI%%-*}/$b" ]; then
    cp -f "$APKDIR/lib/${ABI%%-*}/$b" "$TMP.$name" 2>/dev/null || rm -f "$TMP.$name"
  fi
  if [ -s "$TMP.$name" ]; then
    log "tool $name <- $APKDIR/lib/${ABI%%-*} (extracted lib dir)"
  else
    rm -f "$TMP.$name"
    untar_one "$e" "$TMP.$name" || log "WARN: missing $e in apk"
  fi
done

log "installing into $MAGISKBIN"
mkdir -p "$MAGISKBIN" || die "cannot create $MAGISKBIN"
if [ "$ROOTED" = "1" ]; then
  mkdir -p /data/adb/modules /data/adb/post-fs-data.d /data/adb/service.d \
    || die "cannot create /data/adb/* (is /data decrypted?)"
  chmod 700 /data/adb
fi
for f in "$TMP".*; do
  [ -e "$f" ] || continue
  mv -f "$f" "$MAGISKBIN/${f##*.mgstmp.}"
done

# scripts + assets, exactly the list Magisk's own installer pulls
for a in util_functions.sh boot_patch.sh addon.d.sh stub.apk module_installer.sh \
         uninstaller.sh app_functions.sh bootctl; do
  untar_one "assets/$a" "$MAGISKBIN/$a" || log "note: assets/$a not present in this build"
done
for c in futility kernel_data_key.vbprivk kernel.keyblock; do
  untar_one "assets/chromeos/$c" "$MAGISKBIN/chromeos/$c" || true
done

if [ "$ROOTED" = "1" ]; then
  chown -R 0:0 "$MAGISKBIN" 2>/dev/null
fi
chmod -R 755 "$MAGISKBIN" 2>/dev/null
chmod 644 "$MAGISKBIN"/util_functions.sh "$MAGISKBIN"/app_functions.sh 2>/dev/null
chmod +x "$MAGISKBIN"/magisk* "$MAGISKBIN"/busybox 2>/dev/null

# --------------------------------------------------------------- 2. self-check
# Which file IS the runtime?  Modern builds ship one `magisk`; the 25.x-era
# layout (vvb2060 lite) ships `magisk32`/`magisk64` and has no `magisk` at all.
# Resolve it, and give the old layout back its `magisk` name with a symlink so
# that everything downstream (our shim, modules, `magisk -c`) has one entry
# point -- Magisk dispatches applets on argv[0] and "magisk" is the main
# command, which is exactly what a symlink to magisk32/magisk64 produces.
BIN=""
for c in magisk magisk32 magisk64; do
  if [ -x "$MAGISKBIN/$c" ]; then BIN="$MAGISKBIN/$c"; BINNAME=$c; break; fi
done
[ -n "$BIN" ] || die "no magisk* binary at $MAGISKBIN (found: $(ls "$MAGISKBIN" | tr '\n' ' '))"
if [ "$BINNAME" != "magisk" ]; then
  case "$ABI" in
    armeabi-v7a|x86) pick=magisk32 ;;
    *)               pick=magisk64 ;;
  esac
  [ -x "$MAGISKBIN/$pick" ] || pick=$BINNAME
  ln -sf "$pick" "$MAGISKBIN/magisk" 2>/dev/null \
    && log "runtime: $BINNAME only (old layout) -- symlinked magisk -> $pick" \
    || log "runtime: $BINNAME only and symlink failed; callers must use $BINNAME"
fi
# Remember the answer for the shim (it must not have to guess).
printf '%s\n' "${BINNAME}" > "$MAGISKBIN/.ghostlock_bin" 2>/dev/null
# `-c` prints "<ver>:<flavour>:<build> (<code>)" and works without a daemon.
# (`-v`/`-V` talk to magiskd, so they fail until stage 5 has run.)
GOT_VER=$("$MAGISKBIN/magisk" -c 2>&1 | tail -1)
log "magisk -c = ${GOT_VER:-<no answer>}   (apk says $MAGISK_VER ... $MAGISK_VER_CODE)"
case "$GOT_VER" in
  *"$MAGISK_VER"*) : ;;
  *) log "WARNING: '$GOT_VER' does not look like the apk's version $MAGISK_VER" ;;
esac
# Magisk's own env_check() list is about BOOT PATCHING
# (busybox magiskboot magiskinit util_functions.sh boot_patch.sh).  We never
# touch the boot image -- that is the anti-brick rule -- so require only what
# this runtime actually needs, and report the boot-only ones separately instead
# of refusing to deploy a lite build that legitimately lacks them.
MISSING=""
for f in busybox magiskpolicy util_functions.sh; do
  [ -f "$MAGISKBIN/$f" ] || MISSING="$MISSING $f"
done
BOOTONLY=""
for f in magiskboot magiskinit boot_patch.sh addon.d.sh; do
  [ -f "$MAGISKBIN/$f" ] || BOOTONLY="$BOOTONLY $f"
done
UFVER=$(grep -m1 "^MAGISK_VER=" "$MAGISKBIN/util_functions.sh" 2>/dev/null)
UFCODE=$(grep -m1 "^MAGISK_VER_CODE=" "$MAGISKBIN/util_functions.sh" 2>/dev/null)
log "env_check: missing=[${MISSING# }] boot-only-missing=[${BOOTONLY# }] util_ver=$UFVER util_code=$UFCODE"
[ -z "$MISSING" ] || die "runtime incomplete: missing${MISSING}"
[ "$UFVER" = "MAGISK_VER='$MAGISK_VER'" ] || die "version string mismatch in util_functions.sh"
status files-ok "magisk $MAGISK_VER ($ABI, bin=$BINNAME)"

# Everything past this point changes the running system.
if [ "$ROOTED" = "0" ] && { [ "$APPLY_POLICY" = "1" ] || [ "$START_DAEMON" = "1" ] \
     || [ "$RUN_STAGES" = "1" ] || [ "$RESTART_ZYGOTE" = "1" ] || [ "$PROTECT_BOOT" = "1" ]; }; then
  die "policy/daemon/stages/zygote/protect-boot all require root"
fi

# --------------------------------------------------- 3. anti-brick: freeze boot
# The one thing that can brick this device is something writing the boot /
# init_boot / vbmeta partitions -- which is exactly what the Magisk app's
# "Install" (direct install) and "Uninstall" do.  Rather than hijacking the app,
# make the operation impossible at the kernel level: BLKROSET.  This is
# APK-agnostic, command-agnostic and survives any Magisk UI change; we keep root,
# so we can always clear it again.
if [ "$PROTECT_BOOT" = "1" ]; then
  log "protecting boot partitions (blockdev --setro)"
  for part in boot init_boot vbmeta vbmeta_system dtbo recovery; do
    for dev in /dev/block/by-name/$part /dev/block/bootdevice/by-name/$part; do
      [ -e "$dev" ] || continue
      if blockdev --setro "$dev" 2>>"$LOG"; then
        log "  RO: $dev"
      else
        log "  FAILED to set RO: $dev"
      fi
    done
  done
  status boot-protected
fi

# ------------------------------------------------------------ 4. sepolicy patch
if [ "$APPLY_POLICY" = "1" ]; then
  mkdir -p "$BACKUP"
  cat /sys/fs/selinux/policy > "$BACKUP/policy.orig" 2>/dev/null \
    && log "policy backed up -> $BACKUP/policy.orig" \
    || log "WARNING: could not back up current policy"
  log "magiskpolicy --help (probe)"
  "$MAGISKBIN/magiskpolicy" --help >>"$LOG" 2>&1 || true
  log "applying live sepolicy patch"
  # Verified on the target (2026-10-03): `magiskpolicy --help` offers
  #   --live    immediately load sepolicy into the kernel
  #   --magisk  apply built-in Magisk sepolicy rules
  # and with no --load/--load-split/--compile-split it reads the CURRENT live
  # policy from /sys/fs/selinux/policy.  That pair is exactly what magiskinit
  # does at boot, which is why this can be replayed at runtime.
  if "$MAGISKBIN/magiskpolicy" --magisk --live >>"$LOG" 2>&1; then
    log "policy reloaded (magisk rules applied)"
    status policy-ok
  else
    log "!! policy patch FAILED -- rollback with: cat $BACKUP/policy.orig > /sys/fs/selinux/load"
    status failed "policy patch failed"
    exit 1
  fi
else
  log "policy patch SKIPPED (pass --apply-policy)"
fi

# ------------------------------------------------------------------ 5. daemon
if [ "$START_DAEMON" = "1" ]; then
  log "starting magiskd"
  "$MAGISKBIN/magisk" --daemon >>"$LOG" 2>&1
  log "magisk --daemon rc=$?"
  sleep 2
  log "magiskd processes: $(ps -A -o NAME 2>/dev/null | grep -c magiskd)"
  status daemon
else
  log "daemon start SKIPPED (pass --daemon)"
fi

# ------------------------------------------------------------- 6. boot stages
if [ "$RUN_STAGES" = "1" ]; then
  for stage in --post-fs-data --service --boot-complete; do
    log "stage $stage"
    "$MAGISKBIN/magisk" "$stage" >>"$LOG" 2>&1
    log "  rc=$?"
  done
  log "post-fs-data.d scripts: $(ls /data/adb/post-fs-data.d 2>/dev/null | wc -l)"
  status stages
else
  log "boot stages SKIPPED (pass --stages)"
fi

# ------------------------------------------------------------------ 7. zygote
# Only now do mounted modules and Zygisk reach newly spawned apps; the ordinary
# way to express that is to let init respawn zygote.
if [ "$RESTART_ZYGOTE" = "1" ]; then
  ZPID=$(pidof zygote)
  log "restarting zygote (pid=${ZPID:-none})"
  [ -n "$ZPID" ] && kill -9 "$ZPID" 2>/dev/null
  sleep 3
  log "zygote now: ${ZPID:-} -> $(pidof zygote)"
  status zygote-restarted
fi

log "done"
# `magisk_ver` is what the app's UI reads back ("jailbroken: <ver>").
[ -n "$STATUS" ] && printf 'magisk_ver=%s\n' "$MAGISK_VER (${ABI})" >> "$STATUS"
status ready "magisk $MAGISK_VER ($ABI)"
exit 0
