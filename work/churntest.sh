#!/system/bin/sh
(nohup /data/local/tmp/churn_fork.sh 1 110 >/dev/null 2>&1 </dev/null &)
sleep 5
A=$(awk '/^pgalloc/{s+=$2} END{print s+0}' /proc/vmstat)
sleep 3
B=$(awk '/^pgalloc/{s+=$2} END{print s+0}' /proc/vmstat)
echo "churn pages/s = $(( (B-A)/3 ))   procs=$(ls /proc | grep -c '^[0-9]')"
echo "--- chain under churn ---"
sh /data/local/tmp/chain.sh
