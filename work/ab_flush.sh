#!/system/bin/sh
# A/B the two GHOSTLOCK_FLUSH bits inside the balloon stress harness.
#
# Why: every recent run prints flush_poked(pre=8 post=8), i.e. the post-close
# burst (bit 1) DOES fire -- the port's own comment says it never has, so that
# assumption is stale.  Bit 1 runs AFTER close(memfd_leak) and before the first
# reclaim send, so it puts eight close() syscalls (each an fput, and for an mm
# fd a possible mmput) inside the one window that must stay allocation-free.
# Bit 0 runs before the target free and has separate evidence for being
# load-bearing.  This measures the win rate of FLUSH=3 vs FLUSH=1 under the
# same stress, by reading the kpageflags witness (needs root).
#
#   usage: su -c 'sh /data/local/tmp/ab_flush.sh <runs> <flush-mask>'
cd /data/local/tmp || exit 1
N=${1:-6}
MODE=${2:-3}
win=0
for i in $(seq 1 "$N"); do
  out=$(GHOSTLOCK_DIAG=1 GHOSTLOCK_CE=locked GHOSTLOCK_BALLOON_MB=250 \
        GHOSTLOCK_PRESTEAL=1 GHOSTLOCK_PRESTEAL_PAIRS=150 GHOSTLOCK_FLUSH="$MODE" \
        /data/local/tmp/gl132 --spray-only 2>&1)
  line=$(echo "$out" | grep -a 'verify]   pfn=.*\*' | head -1)
  chead=$(echo "$line" | sed -n 's/.*chead=\([0-9]\).*/\1/p')
  slump=$(echo "$line" | sed -n 's/.*slab=\([0-9]\).*/\1/p')
  disc=$(echo "$out" | grep -ac 'target slab discarded')
  poked=$(echo "$out" | grep -ao 'flush_poked(pre=[0-9]* post=[0-9]*)' | head -1)
  [ "$chead" = "1" ] && win=$((win+1))
  echo "FLUSH=$MODE run=$i chead=${chead:-?} slab=${slump:-?} discarded=$disc $poked"
done
echo "FLUSH=$MODE WINS=$win/$N"
