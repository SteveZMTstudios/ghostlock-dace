#!/system/bin/sh
# /data/local/tmp/su -- bridge to Magisk's su.
#
# WHY THIS EXISTS: on this device /product/bin/su is a Mobvoi stub that always
# denies (it even SIGILLs -> exit 132).  Magisk normally exposes its own su by
# bind-mounting over /product/bin (see the daemon's worker tree,
# $MAGISKTMP/.magisk/worker/product/bin/{su,resetprop,magisk}), but that module
# mount has not been brought up here -- so PATH still resolves to the stub.
#
# /product is part of the super dynamic partition: with the bootloader LOCKED,
# writing anything there is a PERMANENT brick.  So this bridge lives in /data and
# never touches a partition.  Use it as:  /data/local/tmp/su -c 'id'
MT=/debug_ramdisk
for m in "$MT/magisk" /data/adb/magisk/magisk; do
  if [ -x "$m" ]; then
    MAGISKTMP="$MT" exec "$m" su "$@"
  fi
done
echo "su: no magisk runtime found (looked in $MT and /data/adb/magisk)" >&2
exit 127
