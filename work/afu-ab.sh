#!/usr/bin/env bash
# =============================================================================
# afu-ab.sh -- an INTERLEAVED, CERTIFIED A/B on the AFU free path.
#
# WHY THIS EXISTS (and why the day's numbers were not usable)
#
# Steve asked two questions that this file answers structurally:
#   (1) "did every round -- including every post-crash round -- actually enter the
#        PIN and reach RUNNING_UNLOCKED?"   Audited: no run directory held any
#       regime evidence, so 15 of 16 attempts were unauditable.
#   (2) "so how can you say that was AFU?"   I could not.
#
# Both are fixed by delegating every attempt to afu-shot.sh, which (a) gates on
# `Unlock time:` before it touches the exploit, (b) writes regime.txt into the run
# directory, and (c) verifies every arm key on the DEVICE by name and value.
#
# ARMS -- and the reason it is exactly these two:
#   A  delivery config, i.e. the recipe verbatim
#      (GHOSTLOCK_FLUSH=0 + GHOSTLOCK_PRESTEAL=0 + PAIRS=48 + W2_SECOND=realcred)
#   B  the free path ON:  GHOSTLOCK_FLUSH=1 + GHOSTLOCK_PRESTEAL=2
#
#   Both keys drive `pcp->count` past `high`, which pushes the target's four
#   freed pages through free_pcppages_bulk() INTO BUDDY, where add_to_free_list()
#   inserts at the TAIL while the allocator takes from the HEAD -- so a freshly
#   freed block is handed out LAST.  They are one mechanism, so they are one arm;
#   separating them is a follow-up only if B and A differ.
#
# PRE-REGISTERED CRITERION (written before the runs, and it is what makes this a
# measurement rather than a lottery):
#   If the free path is the binding constraint at AFU, arm B's certified samples
#   must show walk_won = 0 far more often than arm A's, and A must be the only
#   arm that reaches `doors open`.
#   If both arms look the same, the free path is NOT the constraint and that
#   hypothesis joins the list of ones this project has already killed
#   (stamp ageing, pageblock migratetype, churn/settle, footprint, CPU ownership,
#   PCP drain by MOVRECLAIM).
#
# STOPPING RULE: a `doors open` means root EXISTS -- the prize, and the only thing
# the whole project is for.  With STOP_ON_WIN=1 (default) the batch stops there
# and keeps it, so the batch can never destroy what it just produced (that is
# exactly how the 13:15 root was lost).  STOP_ON_WIN=0 measures the full design
# at the price of throwing root away on the first win.
#
# Safety: /data only, never a partition, never persist.
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1

ROUNDS="${ROUNDS:-3}"          # interleaved rounds; each round runs every arm once
SEQ="${SEQ:-A B}"              # the sequence INSIDE a round
BIN="${BIN:-gl223}"
WAIT="${WAIT:-360}"
STOP_ON_WIN="${STOP_ON_WIN:-1}"

run_arm() {
  local arm="$1" extra="$2"
  echo ""
  echo "################ arm=$arm  extra='${extra:-<none>}' ################"
  if [ -n "$extra" ]; then
    BIN="$BIN" WAIT="$WAIT" EXTRA_KV="$extra" UNLOCK_PIN="${UNLOCK_PIN:-}" \
      bash afu-shot.sh slot1
  else
    BIN="$BIN" WAIT="$WAIT" UNLOCK_PIN="${UNLOCK_PIN:-}" bash afu-shot.sh slot1
  fi
}

declare -A CERT WON WALK
for a in A B; do CERT[$a]=0; WON[$a]=0; WALK[$a]=0; done

for r in $(seq 1 "$ROUNDS"); do
  for arm in $SEQ; do
    case "$arm" in
      A) extra="" ;;
      B) extra="GHOSTLOCK_FLUSH=1;GHOSTLOCK_PRESTEAL=2" ;;
      *) echo "[fatal] unknown arm '$arm'"; exit 2 ;;
    esac
    out="$(run_arm "$arm" "$extra")"
    printf '%s\n' "$out" | tail -6

    dir="$(printf '%s\n' "$out" | sed -n 's/^\[out\] //p' | tail -1)"
    res="$(printf '%s\n' "$out" | sed -n 's/^\[verdict\].*result=\([^ ]*\).*/\1/p' | tail -1)"
    won="$(printf '%s\n' "$out" | sed -n 's/.*walk_won=\([0-9]*\).*/\1/p' | tail -1)"
    cert=0
    [ -n "${dir:-}" ] && [ -f "$dir/regime.txt" ] && \
      grep -q 'unlock_time=.*[0-9]' "$dir/regime.txt" && cert=1
    echo "[certified] arm=$arm dir=${dir:-?} certified=$cert result=${res:-?} walk_won=${won:-?}"
    [ "$cert" = 1 ] || { echo "[certified] NOT counted (no usable regime evidence)"; continue; }
    CERT[$arm]=$(( ${CERT[$arm]} + 1 ))
    case "${won:-0}" in ''|*[!0-9]*) won=0 ;; esac
    WALK[$arm]=$(( ${WALK[$arm]} + won ))
    if [ "${res:-}" = "DOORS-OPEN" ]; then
      WON[$arm]=$(( ${WON[$arm]} + 1 ))
      if [ "$STOP_ON_WIN" = "1" ]; then
        echo ""
        echo "########## STOP_ON_WIN: arm $arm reached doors open -- root EXISTS, batch stops ##########"
        break 3
      fi
    fi
  done
done

echo ""
echo "================ CERTIFIED TALLY ================"
for a in A B; do
  printf 'arm %s: certified=%s  doors_open=%s  total_walk_won=%s\n' \
    "$a" "${CERT[$a]}" "${WON[$a]}" "${WALK[$a]}"
done
echo "Only rows with certified=1 count.  A run whose log did not archive is NOT a sample."
