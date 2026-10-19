#!/usr/bin/env bash
# afu-ab-presteal-hold.sh [N_PER_ARM] -- bounded INTERLEAVED AFU A/B: does HOLDING the order-2
# presteal pool through the reclaim window fix W1's reclaim miss?
#
# Mechanism (from the round141 DIAG=2 result + util.c):
#   * the payload's own slab oracle says the target mm_struct slab IS discarded ("slabs 50->49 (-1)
#     -> target slab discarded") -- so the FREE is correct; the miss is REACHABILITY.
#   * buddy add_to_free_list() is TAIL-append and __rmqueue_smallest() takes the HEAD, so a block
#     freed LAST sits at the TAIL while the skb-frag allocs (SKB_FRAG_SIZE == ORDER_SIZE == 16 KiB,
#     i.e. the same order-2 list) eat from the HEAD.  The target is only reached after ~(free
#     order-2 blocks) allocations -- on this machine that is borderline against the 1248 sends,
#     which is exactly the ~12-15% we measure.
#   * GHOSTLOCK_PRESTEAL=1 + GHOSTLOCK_PRESTEAL_HOLD=1 allocates the pool EARLY and HOLDS it through
#     the whole window (util.c:2434 / 2765-2790: released only AFTER the reclaim), so the order-2
#     list is drained when the target is freed -> the target lands near the head -> the frags take it.
#     (PRESTEAL=0/2 never do this: 2 allocates-then-releases, and the release happens in FRONT of the
#     target, i.e. it puts blocks AHEAD of it.)
#
# Arms (interleaved; all + SYNTH_CRED + the sc0 arm = no W2 second shot):
#   pre0   : GHOSTLOCK_PRESTEAL=0                         (control = today's recipe)
#   hold40 : GHOSTLOCK_PRESTEAL=1 HOLD=1 PAIRS=40         (the port's own PAIRS default)
#   hold16 : GHOSTLOCK_PRESTEAL=1 HOLD=1 PAIRS=16         (lighter drain, leaves reclaim headroom)
#
# Watch for: OOM/`[spray] order-2 pool: held N` in the log. A very large held count with memfree->0
# can starve the frag reclaim instead of helping, which is why the lighter arm exists.
# Safety: /data + /cache only; root-owned stray = RESULT (exit 8, stop, never reboot it).
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-2}"
BIN="${BIN:-glsc}"
BASE='GHOSTLOCK_SYNTH_CRED=1;GHOSTLOCK_SETTLE_MINMS=3000;GHOSTLOCK_SETTLE_MAXMS=20000'
PRE0="$BASE;GHOSTLOCK_PRESTEAL=0"
H40="$BASE;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=40"
H16="$BASE;GHOSTLOCK_PRESTEAL=1;GHOSTLOCK_PRESTEAL_HOLD=1;GHOSTLOCK_PRESTEAL_PAIRS=16"
OUT="abpresteal-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
echo "BIN=$BIN N_per_arm=$N OUT=$OUT" | tee "$OUT/run.txt"

stop=0
for i in $(seq 1 "$N"); do
  for arm in pre0 hold40 hold16; do
    [ "$stop" = 1 ] && break
    case "$arm" in pre0) EK="$PRE0" ;; hold40) EK="$H40" ;; hold16) EK="$H16" ;; esac
    echo "=== attempt arm=$arm rep=$i ===" | tee -a "$OUT/run.txt"
    EXTRA_KV="$EK" UNLOCK_PIN=8848 BIN="$BIN" WAIT=300 bash afu-shot-sc0.sh sc0 2>&1 | tr -d '\r' \
      | tee "$OUT/$arm-$i.log" | grep -E "^\[(verdict|keep|stray|out)\]" | tee -a "$OUT/run.txt"
    v="$(grep -m1 '\[verdict\]' "$OUT/$arm-$i.log")"
    d="$(grep -m1 '^\[out\]' "$OUT/$arm-$i.log" | awk '{print $2}')"
    if [ -n "$d" ] && [ -f "$d/gl.log" ]; then
      echo "  --- pool / reclaim / walks ---" | tee -a "$OUT/run.txt"
      grep -aE "order-2 pool: held|\[spray\] reclaim:|=== W1|=== W2|walk#|route won|doors open|witness\[W" \
        "$d/gl.log" | head -18 | tee -a "$OUT/run.txt"
    fi
    case "$v" in *DOORS-OPEN*|*keep*|*exit\ 8*) echo "  *** stopping: $v" | tee -a "$OUT/run.txt"; stop=1 ;; esac
  done
done
echo "--- tally ---" | tee -a "$OUT/run.txt"
for a in pre0 hold40 hold16; do grep -aE '^\[verdict\]' "$OUT"/$a-*.log 2>/dev/null | sed "s/^/$a /" | tee -a "$OUT/run.txt"; done
echo "OUT=$OUT"
