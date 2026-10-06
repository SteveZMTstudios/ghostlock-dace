#!/system/bin/sh
# pkg-watch.sh -- sample the manager's package state continuously so that the
# moment it disappears is pinned to a phase: which hunt attempt, before or after
# which reboot, BFU or AFU.
#
# WHY: the disappearance is the anomaly to explain (Steve, 2026-10-05) -- not a
# condition to paper over with a reinstall.  Two mechanisms are already known:
#   * a HARD RESET makes f2fs roll back to its last checkpoint -- pstore shows
#     recover_data/recover_inode plus a checkpoint version at every boot after a
#     panic, and a just-installed app lives past that checkpoint only if `sync`
#     was called.  This explains a package vanishing minutes after install.
#   * the ORIGINAL manager (installed long before this session) also vanished
#     once, which that mechanism does NOT explain.  This watcher is here to catch
#     the second kind: if the app disappears with no panic in between, the cause
#     is ours (candidates: the payload's `restorecon -R /data/system`, which
#     relabels the directory holding the package manager's state files; or the
#     exploit's stray kernel writes landing on fs metadata).
#
# Run:  adb shell 'nohup sh /data/local/tmp/pkg-watch.sh >/dev/null 2>&1 &'
# Read: adb shell cat /data/local/tmp/pkg-watch.log
OUT=/data/local/tmp/pkg-watch.log
P=com.topjohnwu.magisk
echo "=== pkg-watch start $(date) ===" >> "$OUT"
while :; do
  ap=$(pm path "$P" 2>/dev/null | sed 's/^package://' | tr -d '\r')
  if [ -n "$ap" ]; then
    st=$(stat -c '%s' "$ap" 2>/dev/null)
    sh=$(toybox sha256sum "$ap" 2>/dev/null | cut -c1-16)
    n=$(pm list packages 2>/dev/null | grep -c "^package:$P$")
    line="PRESENT size=$st sha16=$sh pmlist=$n"
  else
    line="ABSENT  pm-path-empty  pmlist=$(pm list packages 2>/dev/null | grep -c "^package:$P$")"
  fi
  printf '%s up=%s boot=%s ce=[%s] %s\n' \
    "$(date +%H:%M:%S)" "$(cut -d' ' -f1 /proc/uptime)" \
    "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | cut -c1-8)" \
    "$(getprop sys.user.0.ce_available)" "$line" >> "$OUT"
  sleep 10
done
