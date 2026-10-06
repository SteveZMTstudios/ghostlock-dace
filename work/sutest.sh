#!/system/bin/sh
cd /data/local/tmp || exit 1
echo "--- 0) what the doors look like as ROOT (labels) ---"
./su -c "ls -laZ /data/local/tmp/su /data/local/tmp/glroot.sock" </dev/null 2>&1 | tr -d '\r' | head -3
echo "=== su behaviour on this boot (uid=$(id -u)) ==="
echo "--- 1) su -c 'id -u; getenforce'  (exec mode: clean, no echo) ---"
./su -c 'id -u; getenforce' </dev/null 2>&1 | tr -d '\r'
echo "--- 2) su -i over a pipe ---"
OUT=$(printf 'id -u\nexit\n' | ./su -i 2>&1)
echo "$OUT" | tr -d '\r'
case "$OUT" in
  *"can't find tty fd"*)           echo "  FAIL: still no tty";;
  *"won't have full job control"*) echo "  FAIL: no job control";;
  *)                               echo "  PASS: no tty warnings";;
esac
case "$OUT" in *0*) echo "  PASS: root value came back";; *) echo "  FAIL: no root value";; esac
echo "--- 3) is the far side REALLY on a tty?  tty(1) must name /dev/pts/N ---"
printf 'tty\nexit\n' | ./su -i 2>&1 | tr -d '\r' | grep -E '/dev/pts|not a tty' || echo "  (no tty line)"
echo "--- 4) bare su (no args) is interactive ---"
printf 'echo BARE-SU-OK uid=$(id -u)\nexit\n' | ./su 2>&1 | tr -d '\r' | grep -E 'BARE-SU-OK|tty fd'
echo "--- 5) job control: background job + jobs ---"
printf 'sleep 2 &\njobs\nexit\n' | ./su -i 2>&1 | tr -d '\r' | grep -iE 'sleep|no job' | head -3
