#!/usr/bin/env bash
# =============================================================================
# afu-geom-ab.sh -- paired, interleaved A/B on the AFU reclaim GEOMETRY.
#
# WHY THIS KNOB.  The AFU tally is 0/16 with a single dominant signature:
# rt_mutex_adjust_prio_chain+0x4b8, 12 of 16 (the other 4 are +0x1b0).  Decoded
# from the kernel image, +0x4b8 is rt_mutex_top_waiter()'s
#     ldr x0,[x27,#0x10]   ; x0 = lock->waiters.rb_leftmost
#     cbz x0, ...
#     ldr x8,[x0,#0x38]    ; w->lock        <-- faults
# with x27 = waiter->lock, and x27 comes from the SAME slot the +0x1b0 crash
# reads (x28 is on a kernel stack = the stamped dead futex frame).  So the stamp
# DID deliver our fake_lock; what is wrong is the memory it points at.
#
# The page template is ours and known: util.c writes
#     put64(p, S_LOCK+0x08, S_W0P)   ; waiters.rb_root     = page + W0_OFF
#     put64(p, S_LOCK+0x10, S_W0P)   ; waiters.rb_leftmost = page + W0_OFF
# so [x27+0x10] should be page+0x1180 (kernel, low 12 bits 0x180).
# Measured over ALL archives: +0x4b8 has x0 = a USER address in 62/62 cases and
# its low 12 bits are 0xff0 in 62/62 cases -- a stack-pointer fingerprint, not
# random garbage and not our template.  => the page at `base` is NOT ours.
#
# FOOTPRINT ARITHMETIC (common.h: SKB_FRAG_SIZE = ORDER_SIZE = 16 KiB = 4 pages):
#     reclaim  48 pairs x ~26 frags = 1248 frags            = ~4992 pages ~ 20 MB
#     presteal 40 pairs             = ~1040 order-2 blocks   = ~4160 pages ~ 16 MB
#     total                                                  = ~9152 pages ~ 36 MB
# AFU memfree measured in these very batches: 11.8 - 14.7 MB (3020-3760 pages).
# The working set is LARGER THAN THE WHOLE FREE POOL, so no ordering argument can
# save it: the allocations cannot all be served, and the ones that are get
# recycled/older blocks rather than the block we just freed.
#
# And common.h says the port knows the price it is paying:
#   "presteal_pool(0) releases ~1040 order-2 blocks one instruction before
#    close(memfd_leak), so the target block is one entry among a thousand and the
#    reclaim used to queue only 416 frags -- it could never exhaust the pool and
#    reach a target that was not already the very next one popped."
# i.e. the design deliberately buries the target and then brute-forces it.  That
# is affordable with tens of MB free (BFU) and impossible at AFU.
#
# ARM B is therefore upstream's own geometry, scaled to this device's order-2
# slab: no pool at all, and a spray small enough to fit, so the target block is
# on the per-CPU LIFO head and a handful of frags pops it.  UPSTREAM'S PREPARE
# TAIL IS EXACTLY THIS: "Two frees (the shaping page, then the target slab) with
# NOTHING in between, so the target lands on the PCP LIFO head and 4 frag
# allocations suffice" (util.c, PORT DEVIATION LEDGER).
#
# FALSIFIABLE PREDICTION, written before the run:
#   If the AFU failure is the impossible footprint + buried target, arm B moves
#   the crash site OFF +0x4b8 -- either doors-open, or +0x1b0 (stamp, not page),
#   or a new address -- and its x0 at +0x4b8 (if it still occurs) stops being a
#   user address.  If arm B is still 100% +0x4b8 with x0 a user address, then the
#   footprint/ordering is NOT the AFU variable, this note is wrong, and the next
#   single variable is the mm_struct SLUB state (the sweep's own TRIM note:
#   the reclaim needs the slab cache to take NEW pages, and a cache that already
#   has free objects from churn will not).
#
# ARM VERIFICATION is done by presteal-sweep.sh off the DEVICE, by name AND
# value, and it refuses to measure otherwise (learned 2026-10-08: an A/B ran the
# same arm twice because the host file was right and the device's was not).
#
# Safety: /data only, never a partition, never persist.
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
export ANDROID_SERIAL="${ANDROID_SERIAL:-C101X36101815}"
ROUNDS="${ROUNDS:-2}"
PER="${PER:-2}"
BIN="${BIN:-gl223}"
PIN="${UNLOCK_PIN:-}"

echo "# ARM A = baseline       : PRESTEAL=2, PAIRS=48  (~9152 pages of demand)"
echo "# ARM B = upstream-like  : PRESTEAL=0, PAIRS=6   (~624 pages of demand)"
echo "# bin=$BIN  rounds=$ROUNDS  attempts/arm/round=$PER  $(date '+%F %T')"

adb start-server >/dev/null 2>&1
adb -s "$ANDROID_SERIAL" wait-for-device 2>/dev/null
echo "# warm: $(adb -s "$ANDROID_SERIAL" shell getprop ro.product.device 2>/dev/null | tr -d '\r')"

for r in $(seq 1 "$ROUNDS"); do
  for arm in A B; do
    if [ "$arm" = A ]; then a_pairs=48; a_pre=2;  hdr="PRESTEAL=2, PAIRS=48"
    else                    a_pairs=6;  a_pre=0;   hdr="PRESTEAL=0, PAIRS=6"; fi
    echo
    echo "########## round $r  arm $arm  $(date '+%H:%M:%S')  [$hdr]"
    PAIRS="$a_pairs" PRESTEAL="$a_pre" BIN="$BIN" VALUES=40 PER_VAL="$PER" \
      POLL_MAX=200 AFU=1 UNLOCK_PIN="$PIN" \
      bash presteal-sweep.sh 2>&1 | tail -22
  done
done
echo "=== DONE $(date '+%F %T')"
