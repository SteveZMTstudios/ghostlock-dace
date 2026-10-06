#!/usr/bin/env bash
# =============================================================================
# sweep-analyze.sh <sweep-dir> -- recompute the per-attempt table from the
# archived payload logs, without re-running anything.
#
# WHY a separate analyser: the sweep script's own CSV used `grep -c X || echo 0`,
# and `grep -c` already prints "0" while exiting non-zero -- so a zero count
# emitted TWO lines and split the CSV cell.  Fixing the script in place while it
# was still running is the documented "never overwrite a running script" trap
# (bash reads by offset and can execute misaligned content), so the numbers are
# recomputed here instead.
#
# THE JUDGEMENTS (see the memory note: `write LANDED` is NOT a per-write signal,
# because W1 already set enforce=0 so every later write's checkpoint prints it):
#   W1 landed   <=> "mcast route won ... walk#1"
#   W2 cred     <=> "mcast route won ... walk#2"
#   stage       <=> the last "=== <stage> ===" line
#   cause       <=> the Oops pc + whether the fault address is a USER VA
# =============================================================================
set -u
D="${1:?usage: sweep-analyze.sh <sweep-dir>}"
printf '%-8s %-4s %-18s %-6s %-6s %-28s %s\n' presteal att verdict w1 w2 last_stage panicsite
for v in $(ls "$D" | sed -n 's/^presteal\([0-9]*\)-a[0-9]*\.log$/\1/p' | sort -u); do
  for a in $(ls "$D" | sed -n "s/^presteal${v}-a\([0-9]*\)\.log$/\1/p" | sort -n); do
    L="$D/presteal$v-a$a.log"
    W1=0; W2=0
    grep -q 'route won seq=1 walk#1' "$L" 2>/dev/null && W1=1
    grep -q 'route won seq=1 walk#2' "$L" 2>/dev/null && W2=1
    ST="$(grep -a '^\[\*\] === ' "$L" 2>/dev/null | tail -1 | sed 's/^\[\*\] === //; s/ ===.*//')"
    R="$D/presteal$v-a$a.ramoops.txt"
    PC="$(grep -am1 'pc : ' "$R" 2>/dev/null | sed 's/.*pc : //; s/\/0x.*//')"
    VA="$(grep -am1 'Unable to handle' "$R" 2>/dev/null | grep -oE '[0-9a-f]{16}$' | head -1)"
    # a user VA starts with 0000007f (39-bit user space on this kernel)
    case "$VA" in 0000007f*) CAUSE="user-VA(reclaim miss)";; 00000000*) CAUSE="null";; "") CAUSE="?";; *) CAUSE="kernel-VA";; esac
    printf '%-8s %-4s %-18s %-6s %-6s %-28s %s %s\n' "$v" "$a" "-" "$W1" "$W2" "${ST:-<none>}" "${PC:-?}" "$CAUSE"
  done
done
