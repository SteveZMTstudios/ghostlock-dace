#!/usr/bin/env bash
# One-shot readout for a single app-domain run (live-<tag>.log).
#
# Why this exists: app-shot.sh's depth summary counts `grep` hits, and three of
# the lines that matter most (`child is root!`, `exploit complete`, `root
# channel USABLE`) are pr_success() -- they do NOT reach logcat, so their count
# is always 0 and "child is root 0" is NOT a failure.  This script instead
# prints the lines that are actually diagnostic, in stage order, and flags the
# three ways a run can end (panic / capture timeout / clean exit).
set -u
TAG=${1:?usage: analyze-shot.sh <tag>}
W="$(cd "$(dirname "$0")" && pwd)"
L="$W/live-$TAG.log"
[ -f "$L" ] || { echo "no such log: $L"; exit 1; }

echo "== $TAG =="
printf 'lines=%s  first=%s  last=%s\n' \
  "$(wc -l < "$L")" \
  "$(grep -am1 -oE '^[0-9-]+ [0-9:.]+' "$L" | head -1)" \
  "$(grep -a -oE '^[0-9-]+ [0-9:.]+' "$L" | tail -1)"

END="timeout (capture window closed, device may still be running)"
grep -aq "Kernel panic\|Unable to handle kernel\|Internal error: Oops" "$L" && END="PANIC (kernel oops/panic in the capture)"
grep -aq "payload ready.*\+.*ms" "$L" || END="nothing fired"
echo "end: $END"

echo
echo "-- stage headers + what they aimed at --"
grep -aE "=== W[123]|W3: TIF_SECCOMP\+mode attempt|mcast shape=|pi_tree|store bytes" "$L" \
  | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]\/[^(]+\( *[0-9]+\): //' | tail -30

echo
echo "-- cred readout --"
grep -aE "child uid =|child uid after W2b|child real_cred uid|cred pair|W2b repair routed|second shot" "$L" \
  | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]\/[^(]+\( *[0-9]+\): //'

echo
echo "-- W3 outcome --"
grep -aE "W3 lost the child|W3 .*failed|seccomp probe|lead_seccomp|no app seccomp filter|W3: chain" "$L" \
  | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]\/[^(]+\( *[0-9]+\): //' | tail -12

echo
echo "-- root / channel / magisk --"
grep -aE "child is root|root channel|glroot|magisk|ksud|su shim|handoff|takeover|doors open" "$L" \
  | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]\/[^(]+\( *[0-9]+\): //' | tail -15

echo
echo "-- kernel damage markers --"
grep -aE "rt_mutex_adjust|BUG:|watchdog:|soft lockup|Call trace" "$L" \
  | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]\/[^(]+\( *[0-9]+\): //' | tail -8
