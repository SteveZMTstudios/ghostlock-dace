#!/system/bin/sh
H=/data/local/tmp
echo $$ > $H/.dbgpid
: > $H/.dbgreq; : > $H/.dbgout; : > $H/.dbgstate
i=0
while [ $i -lt 9000 ]; do
  if [ -s $H/.dbgreq ]; then
    n=$(head -1 $H/.dbgreq)
    tail -n +2 $H/.dbgreq > $H/.dbgcmd
    sh $H/.dbgcmd > $H/.dbgout 2>&1
    echo "$n $?" > $H/.dbgstate
    : > $H/.dbgreq
  fi
  i=$((i+1))
  sleep 0.2
done
