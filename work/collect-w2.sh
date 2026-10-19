#!/usr/bin/env bash
# Collect more samples of the W2 real_cred (fresh page) witness vs the second-shot
# outcome, to test "chead=1 -> routed=0".  Runs the SHELL-domain route from the
# already-unlocked device (no reboot), pulls the payload log after each attempt.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG=io.github.ghostlock.dace
OUT=w2samples
mkdir -p "$OUT"

sh_() { timeout 40 adb $SER shell "$1" 2>&1 | tr -d '\r'; }
bid() { sh_ 'cat /proc/sys/kernel/random/boot_id' | grep -oE '^[0-9a-f-]{36}'; }
unlock() {
  for i in $(seq 1 15); do
    sh_ "dumpsys user 2>/dev/null | grep -m1 'Unlock time'" | grep -q '[0-9]' && return 0
    sh_ 'input keyevent 224' >/dev/null; sleep 1
    sh_ 'input keyevent 82'  >/dev/null; sleep 1
    sh_ 'wm dismiss-keyguard' >/dev/null; sleep 1
    sh_ "input text 8848" >/dev/null; sleep 1
    sh_ 'input keyevent 66' >/dev/null; sleep 4
  done
  return 1
}

for i in 1 2; do
  echo "########## sample $i ##########"
  B0="$(bid)"; [ -z "$B0" ] && { echo "  device offline; waiting"; sleep 20; B0="$(bid)"; }
  unlock || echo "  [warn] unlock unconfirmed"
  bash shizuku-start.sh >/dev/null 2>&1; sleep 2
  sh_ "am force-stop $PKG" >/dev/null; sleep 2
  sh_ "am start -n $PKG/.RunActivity --es route shizuku" >/dev/null
  T=0
  while [ "$T" -lt 480 ]; do
    sleep 10; T=$((T+10))
    B="$(bid)"
    if [ -z "$B" ] || [ "$B" != "$B0" ]; then echo "  [PANIC] boot changed after ${T}s"; break; fi
    L="$(sh_ 'tail -1 /data/local/tmp/.ghostlock_native.log 2>/dev/null')"
    case "$L" in
      *"exploit complete"*|*"second shot (fresh page) routed="*|*"ORACLE child"*|*"doors open"*)
        echo "  [done] ${T}s: $L"; break ;;
    esac
  done
  sh_ 'cat /data/local/tmp/.ghostlock_native.log' > "$OUT/s$i.log" 2>/dev/null
  W="$(grep -a 'witness\[W2: real_cred (fresh page)\]: page=' "$OUT/s$i.log" | tail -1 | grep -oE 'chead=[01] -> [A-Za-z()-]+')"
  R="$(grep -a 'second shot (fresh page) routed=' "$OUT/s$i.log" | tail -1 | grep -oE 'routed=[01]')"
  echo "  RESULT chead/witness=[$W]  outcome=[$R]"
  echo "$i|$W|$R" >> "$OUT/results.txt"
done
echo "########## collected ##########"
cat "$OUT/results.txt" 2>/dev/null
