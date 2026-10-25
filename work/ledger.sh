#!/bin/bash
# Rebuild the run ledger from every log that carries a payload "startup context".
# One TSV row per log: time, file, domain, enforce, settle, witness, W1/W2 attempts, outcome, build fingerprint.
# Usage: bash work/ledger.sh > work/SHOT-LEDGER.tsv
cd "$(dirname "$0")" || exit 1
printf "ts\tfile\tattr\tenforce\tboot_ms\tsettle_ms\tcap\thit\tmiss_buddy\tmiss_slab\tw1_att\tw2_att\twon\trooted\tfp\n"
awk '
function flush() {
  if (f == "") return
  fp = ""
  if (tr) fp = fp "trim29,"
  if (gt) fp = fp "gate26,"
  if (om) fp = fp "oom27,"
  if (pb) fp = fp "probe28,"
  if (fp == "") fp = "plain"
  printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%d\t%d\t%s\t%s\t%d\t%d\t%s\n",
         ts, f, attr, enf, boot, sms, scap, hit, mbud, mslab, w1, w2, won, ok, fp
}
FNR == 1 { flush()
           f = FILENAME; ts="-"; attr="-"; enf="-"; boot="-"; sms="-"; scap="-"
           hit=0; mbud=0; mslab=0; w1="-"; w2="-"; won=0; ok=0
           tr=0; gt=0; om=0; pb=0; seents=0 }
{
  if (!seents && match($0, /^[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]/)) {
    ts = substr($0, RSTART, RLENGTH); seents = 1
  }
  if ($0 ~ /startup context/) {
    if (match($0, /attr=[^ ]+/)) attr = substr($0, RSTART + 5, RLENGTH - 5)
    if (match($0, /enforce=[0-9]+/)) enf = substr($0, RSTART + 8, RLENGTH - 8)
    if (match($0, /boot_ms=[0-9]+/)) boot = substr($0, RSTART + 8, RLENGTH - 8)
  }
  if ($0 ~ /\[settle\] firing/) {
    if (match($0, /after [0-9]+ms/)) sms = substr($0, RSTART + 6, RLENGTH - 8)
    scap = ($0 ~ /CAP/) ? "CAP" : "quiet"
  }
  if ($0 ~ /witness\[/ && $0 ~ /-> HIT/) hit++
  if ($0 ~ /witness\[/ && $0 ~ /MISS\(buddy\)/) mbud++
  if ($0 ~ /witness\[/ && $0 ~ /MISS\(slab\)/) mslab++
  if (match($0, /W1: SELinux attempt [0-9]+/)) w1 = substr($0, RSTART + 20, RLENGTH - 20)
  if ($0 ~ /W2:/ && match($0, /attempt [0-9]+/)) w2 = substr($0, RSTART + 8, RLENGTH - 8)
  if ($0 ~ /mcast route won/) won++
  if ($0 ~ /su -c id -> rc=0/ && $0 ~ /magisk:s0/) ok = 1
  if ($0 ~ /post-settle trim/) tr = 1
  if ($0 ~ /leak vote gate/) gt = 1
  if ($0 ~ /self env: oom_score_adj/) om = 1
  if ($0 ~ /self probe: sched_setattr/) pb = 1
}
END { flush() }
' $(grep -al "startup context" *.log final-shots/*.log 2>/dev/null) 2>/dev/null | tr -d '\r'
