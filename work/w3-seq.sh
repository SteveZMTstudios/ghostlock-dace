#!/usr/bin/env bash
# =============================================================================
# w3-seq.sh -- run N rounds of the W3 arms back to back, one bounded attempt at a
# time, and keep a one-line verdict per attempt in .w3seq.log.
#
# Each attempt is w3-one.sh (bounded, self-contained: waits for BFU, pushes the
# recipe for that arm, launches, polls <=240 s, archives, prints a verdict).
# A panic reboot leaves the device at BFU, so the next attempt needs no host
# action.  Arms alternate, so drift cannot be attributed to the arm.
#
# Safety: /data only.
# =============================================================================
set -u
cd "$(dirname "$0")"
N="${N:-5}"
SEQ="${SEQ:-B A}"
: > .w3seq.log
i=0
for r in $(seq 1 "$N"); do
  for arm in $SEQ; do
    i=$((i + 1))
    echo "===== attempt $i  arm $arm  $(date '+%H:%M:%S') =====" >> .w3seq.log
    bash w3-one.sh "$arm" > ".w3one-$i.log" 2>&1
    grep -E "^\[regime\]|^\[verdict\]" ".w3one-$i.log" >> .w3seq.log
  done
done
echo "=== SEQ DONE $(date '+%H:%M:%S') ===" >> .w3seq.log
