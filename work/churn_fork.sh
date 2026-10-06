#!/system/bin/sh
# mm_struct churn: every fork/exit allocates and frees an mm_struct, so this
# churns exactly the slab cache the exploit's target slab lives in -- the
# closest cheap proxy for what an unlocked (AFU) watch does by itself.
# Self-limiting so it cannot outlive the experiment.
N=${1:-2}; D=${2:-90}
i=0
while [ $i -lt $N ]; do
  ( E=$(( $(date +%s) + D )); while [ $(date +%s) -lt $E ]; do ( : ); done ) &
  i=$((i+1))
done
wait
