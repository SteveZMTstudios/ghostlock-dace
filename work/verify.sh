#!/system/bin/sh
# Sample the payload-page witness.  --spray-only never walks, so a MISS is
# harmless here -- that is what makes this a usable instrument at all.
cd /data/local/tmp || exit 1
i=1
while [ $i -le 3 ]; do
  echo "=== probe $i ==="
  /data/local/tmp/su -c 'cd /data/local/tmp && GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_DIAG=1 GHOSTLOCK_FLUSH=1 /data/local/tmp/gl124 --spray-only' </dev/null 2>&1 \
    | grep -aE 'verify\]|slab_base=|reclaim:|TARGET SLAB|geometry' | tail -6
  i=$((i+1))
done
