#!/system/bin/sh
# Second baseline slice: the two files the payload's witness actually reads, plus
# how the buddy order-2 list moves over time.  Read-only, root via su -c.
SU="/product/bin/su -c"
echo "--- pagetypeinfo (root readability + per-order free blocks) ---"
$SU "head -c 400 /proc/pagetypeinfo" 2>&1
echo "--- kpageflags (root readability, 3 PFN samples) ---"
$SU "dd if=/proc/kpageflags bs=8 count=1 skip=1000 2>/dev/null | od -An -tx1" 2>&1
$SU "dd if=/proc/kpageflags bs=8 count=1 skip=100000 2>/dev/null | od -An -tx1" 2>&1
$SU "dd if=/proc/kpageflags bs=8 count=1 skip=200000 2>/dev/null | od -An -tx1" 2>&1
echo "--- buddyinfo over 6 s (order-2 movement) ---"
for i in 1 2 3 4 5 6; do
  $SU "cat /proc/buddyinfo" 2>&1
  sleep 1
done
echo "--- vmstat deltas (alloc/free/compact per second) ---"
$SU "grep -E '^pgalloc|^pgfree|^compact_stall|^pgmigfail' /proc/vmstat" 2>&1
sleep 2
$SU "grep -E '^pgalloc|^pgfree|^compact_stall|^pgmigfail' /proc/vmstat" 2>&1
echo "--- zoneinfo DMA32 detail ---"
$SU "sed -n '/Node 0, zone   DMA32/,/Node 0, zone   Normal/p' /proc/zoneinfo | grep -E 'present|managed|^Pages free|start_pfn'" 2>&1
echo "===== END2 ====="
