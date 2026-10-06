#!/system/bin/sh
cd /data/local/tmp || exit 1
rm -f t20.log
(GHOSTLOCK_TASK_LEAK=1 GHOSTLOCK_MAX_ATTEMPTS=2 GHOSTLOCK_W2_SECOND=realcred \
 GHOSTLOCK_FLUSH=1 GHOSTLOCK_CHILD_EXIT_SECS=45 \
 nohup ./gl120 >>/data/local/tmp/t20.log 2>&1 </dev/null &)
sleep 60
echo "probe=[$(./su -c 'echo ROOT-OK' </dev/null 2>/dev/null | tail -1)]"
echo "--- 1) su -c 'id -u; getenforce'  (exec mode: clean, no echo) ---"
./su -c 'id -u; getenforce' </dev/null 2>&1 | tr -d '\r'
echo "--- 2) su -i over a pipe ---"
OUT=$(printf 'id -u\nexit\n' | ./su -i 2>&1)
echo "$OUT" | tr -d '\r'
case "$OUT" in
  *"can't find tty fd"*)          echo "FAIL: still no tty";;
  *"won't have full job control"*) echo "FAIL: no job control";;
  *)                               echo "PASS: no tty warnings";;
esac
case "$OUT" in *0*) echo "PASS: root value came back";; *) echo "FAIL: no root value";; esac
echo "--- 3) is the far side REALLY on a tty? tty(1) must name /dev/pts/N ---"
printf 'tty\nexit\n' | ./su -i 2>&1 | tr -d '\r' | grep -E '/dev/pts|not a tty' || echo "(no tty line)"
echo "--- 4) bare su (no args) is interactive ---"
printf 'echo BARE-SU-OK uid=$(id -u)\nexit\n' | ./su 2>&1 | tr -d '\r' | grep -E 'BARE-SU-OK|tty fd'
echo "--- 5) job control: a background job must survive ---"
printf 'sleep 2 &\njobs\nexit\n' | ./su -i 2>&1 | tr -d '\r' | grep -iE 'sleep|no job' | head -3
