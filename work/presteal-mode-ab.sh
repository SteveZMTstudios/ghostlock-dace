#!/usr/bin/env bash
# =============================================================================
# presteal-mode-ab.sh -- paired, interleaved A/B/C on GHOSTLOCK_PRESTEAL.
#
# WHY THIS KNOB (this is the port's own pre-registered falsification test, see
# util.c "D4" just above `int use_presteal = 1;`):
#
#   The reclaim allocates order-2 MIGRATE_UNMOVABLE skb frags, and a freed page
#   is filed on the per-CPU list of *its pageblock's* migratetype
#   (free_unref_page_prepare() -> get_pfnblock_migratetype()).  So the handoff
#   can only win while the leak child's mm_struct slab page lives in a pageblock
#   marked UNMOVABLE.  A slab allocation gets an UNMOVABLE pageblock for free
#   exactly when it is served from free_list[UNMOVABLE][2].  Only when the
#   allocator has to go through __rmqueue_fallback() does the pageblock become a
#   bet: steal_suitable_fallback() relabels the stolen block only if
#   free_pages + alike_pages >= pageblock_nr_pages/2, and on a fragmented (AFU)
#   machine pageblocks are too full for that to be relied on.
#
#   Mode 1 (== the current default, and what every archived run used) makes this
#   STRICTLY WORSE at AFU: it empties free_list[UNMOVABLE][2] for the whole
#   spray, forcing the leak child's slab page through the fallback bet.
#   Mode 2 turns it around: the burst is allocated (stealing and relabelling
#   pageblocks to UNMOVABLE) and then released, so the slab allocation finds a
#   stocked UNMOVABLE order-2 list and takes a block whose pageblock is
#   UNMOVABLE *with certainty*.
#   Mode 0 = no pool at all (pure LIFO).
#
#   Author's falsifiable prediction, quoted: "AFU + PRESTEAL=2 should root (or at
#   least the kpageflags witness should report the payload page as ours), while
#   AFU + PRESTEAL=1 keeps failing.  If PRESTEAL=2 changes nothing, the pageblock
#   migratetype is not the deciding variable and this comment is wrong."
#
# MEASURED 2026-10-07: `presteal=2` appears in NO archived log -- this is the
# first run of the arm the port's own analysis says should be the fix.
#
# WHY INTERLEAVED: batch-to-batch drift is enormous on this device (B1 landed W1
# 3/4 and B4', same config plus a W1-irrelevant key, landed 0/4), so consecutive
# batches are not comparable.  Arms are cycled inside one session instead.
#
# ARM VERIFICATION comes from each attempt's OWN log (never from the launcher):
#   mode 1 -> "[spray] order-2 pool: held N frag blocks ... (presteal=1 ...)"
#             and "[spray] reclaim: ... pool(held=N seed=0 rel_pairs=40)"
#   mode 2 -> "[spray] UNMOVABLE seed: allocated N order-2 blocks then released
#             P pairs BEFORE the first slab alloc (presteal=2)"
#             and "pool(held=0 seed=N rel_pairs=0)"
#   mode 0 -> neither pool line, "pool(held=0 seed=0 rel_pairs=0)"
#
# Safety: /data only.  Never a partition, never persist.
# =============================================================================
set -u
cd "$(dirname "$0")"
ARMS="${ARMS:-1 2 0}"
ROUNDS="${ROUNDS:-5}"
BIN_="${BIN:-gl213}"

echo "############ presteal-mode A/B: arms=[$ARMS] rounds=$ROUNDS bin=$BIN_ ############"
for r in $(seq 1 "$ROUNDS"); do
  for m in $ARMS; do
    echo "########## round $r  GHOSTLOCK_PRESTEAL=$m  $(date '+%H:%M:%S')"
    # GHOSTLOCK_PAIRS / PRESTEAL_PAIRS / W2_SECOND stay exactly as in the
    # settled baseline: this is a one-variable test.
    # NO filter pipe here on purpose.  `bash script | grep` puts an external
    # stdio program at the end of the chain, and grep block-buffers when its own
    # stdout is not a tty -- so every progress line sat in a buffer until the
    # invocation exited, which is why a 12-minute attempt looked like a hang and
    # the driver log stayed at 128 bytes.  The caller tees/redirects the whole
    # stream instead; filter the LOG afterwards, never the live stream.
    EXTRA_KV="GHOSTLOCK_PRESTEAL=$m" BIN="$BIN_" VALUES=40 PER_VAL=1 \
      bash presteal-sweep.sh 2>&1
  done
done
echo "=== PRESTEAL MODE A/B DONE $(date '+%H:%M:%S') ==="
