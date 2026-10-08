#!/usr/bin/env bash
# =============================================================================
# audit-regime.sh -- for every archived run, say whether AFU is CERTIFIED.
#
# WHY THIS EXISTS.  Steve asked: "after a reboot you have to type the PIN -- did every
# round, and every post-crash round, actually enter it, and were they all RUNNING_UNLOCKED?
# ... then how can you say that was AFU?"
#
# Audited honestly on 2026-10-08 14:2x: for ALL 17 run directories, `regime.txt` did not
# exist.  The driver printed "[regime] RUNNING_UNLOCKED ..." to stdout and discarded it, so
# my own "this run was AFU" labels were UNAUDITABLE after the fact.  The payload's own
# `ce=` field is a constant string taken from the recipe (ce=locked in EVERY run, including
# both successes) and therefore certifies nothing.
#
# What each kind of evidence is worth:
#   CERTIFIED   regime.txt exists and has Unlock time != <unknown>.  `Unlock time` is set by
#               UserManagerService at the same moment CE is unlocked; nothing but an unlock
#               can set it, and only a reboot can reset it to <unknown>.  A run lasts ~3 min
#               and a reboot aborts it, so a live reading certifies the whole run.
#   GATE-READ   only a driver stdout line "[regime] RUNNING_UNLOCKED" (State, the derived
#               field) -- the gate refuses otherwise, so it is real evidence, but it was not
#               captured inside the archive and cannot be re-checked from the archive.
#   UNVERIFIED  neither.  Must NOT be counted as an AFU sample.
#
# Usage: audit-regime.sh [dir ...]      (default: every sweep-*/ afu-*/ w3-*/ directory)
# =============================================================================
set -u
cd "$(dirname "$0")"
dirs=("$@")
if [ "${#dirs[@]}" -eq 0 ]; then
  mapfile -t dirs < <(ls -d sweep-*/ afu-*/ w3-*/ 2>/dev/null)
fi
printf '%-26s %-11s %-9s %s\n' DIRECTORY EVIDENCE PROCS MEMFREE_REGIME
n_cert=0; n_gate=0; n_unv=0
for d in "${dirs[@]}"; do
  [ -d "$d" ] || continue
  ev="UNVERIFIED"; procs="?"; mf="?"
  if [ -f "$d/regime.txt" ] && grep -q 'unlock_time=.*[0-9]' "$d/regime.txt"; then
    ev="CERTIFIED"; n_cert=$((n_cert+1))
    procs="$(sed -n 's/^procs=//p'  "$d/regime.txt" | head -1)"
    mf="$(sed -n 's/^memfree=//p' "$d/regime.txt" | head -1)"
  else
    # fall back to the payload's own state line: it proves the LOAD, not the regime
    st="$(grep -ah -m1 'state pid=' "$d"/*.log 2>/dev/null)"
    if [ -n "$st" ]; then
      procs="$(printf '%s' "$st" | grep -oE 'procs=[0-9]+' | cut -d= -f2)"
      mf="$(printf '%s' "$st" | grep -oE 'memfree=[0-9]+ kB' | cut -d= -f2- | tr -d 'kB ')"
      ev="GATE-READ?"     # load is real, regime was only asserted by the driver's stdout
      n_gate=$((n_gate+1))
    else
      n_unv=$((n_unv+1))
    fi
  fi
  printf '%-26s %-11s %-9s %s\n' "$d" "$ev" "${procs:-?}" "${mf:-?}"
done
echo
echo "CERTIFIED=$n_cert  GATE-READ(no regime.txt)=$n_gate  UNVERIFIED=$n_unv"
echo
echo "A run may only be counted as an AFU sample when it is CERTIFIED.  Anything else must be"
echo "re-run with afu-shot.sh, which now writes regime.txt before it touches the exploit."
