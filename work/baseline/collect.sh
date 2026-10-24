#!/system/bin/sh
# Collect the 1.75 GB baseline while root is still live.
# Everything here is read-only.  Run as: sh /data/local/tmp/collect.sh
echo "===== BASELINE SW5100/dace (C101X36101815) ====="
echo "--- identity ---"
/product/bin/su -c id 2>&1
echo "--- meminfo ---"
grep -E "^(MemTotal|MemFree|MemAvailable|Slab|SReclaimable|SUnreclaim|KernelStack|PageTables)" /proc/meminfo
echo "--- buddyinfo (order-2 is MM_ORDER) ---"
cat /proc/buddyinfo
echo "--- zoneinfo ---"
grep -E "^Node|^Pages free|^\s+present|^\s+managed" /proc/zoneinfo
echo "--- vmstat ---"
grep -E "^nr_free_pages|^nr_slab_reclaimable|^nr_slab_unreclaimable|^nr_inactive_anon|^nr_active_anon|^pgalloc|^pgfree" /proc/vmstat
echo "--- slabinfo (mm_struct + frag caches) ---"
grep -E "^mm_struct|^skbuff|^kmalloc-2k|^kmalloc-4k|^kmalloc-8k|^task_struct" /proc/slabinfo
echo "--- perf / kptr ---"
cat /proc/sys/kernel/perf_event_paranoid
cat /proc/sys/kernel/kptr_restrict
echo "--- selinux ---"
cat /sys/fs/selinux/enforce
cat /proc/self/attr/current
echo "dmg_sig=$(dmesg 2>/dev/null | grep -c 'called before initial load_policy')"
echo "--- magisk ---"
ls -la /data/adb/magisk 2>&1 | head -3
/product/bin/su -c "magisk -c" 2>&1 | head -3
echo "--- app process (if alive) ---"
P=$(pidof io.github.ghostlock.dace)
if [ -n "$P" ]; then
  grep -E "^(Uid|Seccomp|Threads):" /proc/$P/status
  echo "label=$(cat /proc/$P/attr/current)"
  echo "rss=$(grep VmRSS /proc/$P/status)"
else
  echo "app not running"
fi
echo "===== END ====="
