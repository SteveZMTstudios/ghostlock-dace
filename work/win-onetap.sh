#!/usr/bin/env bash
# Fire the one-tap (shell-domain route) repeatedly until a shot lands, then stop.
# Not a sample-collection run: it exists to PRODUCE a win.  Handles the two ways an
# attempt ends -- a clean failure (device stays up) and a panic (device reboots and
# takes the Shizuku server with it, so it must be re-armed).
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG=io.github.ghostlock.dace
OUT=winattempts
mkdir -p "$OUT"

sh_() { timeout 40 adb $SER shell "$1" 2>&1 | tr -d '\r'; }
bid() { sh_ 'cat /proc/sys/kernel/random/boot_id' | grep -oE '^[0-9a-f-]{36}'; }
wait_boot() {
  local old="$1" b
  for i in $(seq 1 60); do
    sleep 5; b="$(bid)"
    if [ -n "$b" ] && [ "$b" != "$old" ] && [ "$(sh_ 'getprop sys.boot_completed')" = "1" ]; then echo "$b"; return 0; fi
  done
  return 1
}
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
# STRICT win: magiskd in u:r:magisk:s0 AND a bare su returning the same domain.
win() {
  local md su
  md="$(sh_ 'ps -A -o PID,NAME,LABEL 2>/dev/null | grep -i magiskd | head -1')"
  case "$md" in *"u:r:magisk:s0"*) ;; *) return 1 ;; esac
  su="$(sh_ '/debug_ramdisk/magisk su -c "id" 2>&1 | head -1')"
  case "$su" in *"u:r:magisk:s0"*) printf '%s' "magiskd=[$md] su=[$su]"; return 0 ;; esac
  return 1
}

echo "attempt|boot|doors|routed|result" > "$OUT/results.txt"
for n in $(seq 1 8); do
  echo "########## attempt $n ##########"
  B0="$(bid)"; [ -z "$B0" ] && { B0="$(bid)"; sleep 20; }
  unlock || echo "  [warn] unlock unconfirmed"
  bash shizuku-start.sh >/dev/null 2>&1; sleep 2
  sh_ "am force-stop $PKG" >/dev/null; sleep 2
  sh_ 'rm -f /data/local/tmp/magisk-handoff.log' >/dev/null 2>&1
  sh_ "am start -n $PKG/.RunActivity --es route shizuku" >/dev/null
  T=0; RES="timeout"
  while [ "$T" -lt 540 ]; do
    sleep 10; T=$((T+10))
    B="$(bid)"
    if [ -z "$B" ] || [ "$B" != "$B0" ]; then RES="PANIC"; echo "  [PANIC] boot changed at ${T}s"; break; fi
    if win >/dev/null; then RES="WIN"; echo "  [WIN] at ${T}s"; break; fi
    L="$(sh_ 'tail -1 /data/local/tmp/.ghostlock_native.log 2>/dev/null')"
    case "$L" in
      *"exploit complete"*|*"second shot (fresh page) routed="*|*"ORACLE child"*|*"doors open"*)
        RES="finished"; echo "  [finish] ${T}s: $L"; break ;;
    esac
  done
  sh_ 'cat /data/local/tmp/.ghostlock_native.log' > "$OUT/attempt-$n.log" 2>/dev/null
  D="$(grep -ac 'doors open' "$OUT/attempt-$n.log")"
  R="$(grep -a 'second shot (fresh page) routed=' "$OUT/attempt-$n.log" | tail -1 | grep -oE 'routed=[01]' || true)"
  V="$(win || true)"
  echo "  RESULT result=$RES doors=$D ${R:-routed=-} ${V:-<no magisk>}"
  echo "$n|$B0|$D|${R:--}|$RES${V:+ ${V}}" >> "$OUT/results.txt"
  if [ "$RES" = "WIN" ]; then echo "########## SUCCESS on attempt $n ##########"; break; fi
  if [ "$RES" = "PANIC" ]; then
    NB="$(wait_boot "$B0")" && echo "  [boot] back as $NB"
  fi
done
echo "########## done ##########"
cat "$OUT/results.txt"
