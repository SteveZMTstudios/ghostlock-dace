#!/usr/bin/env bash
# afu-upstream.sh [N] -- run the MATURE UPSTREAM native (work/upstream/repo/build/native/ghostlock,
# MM_ORDER=2, with the dace GLK1 profile) in the SHELL domain (adb uid 2000 == the Shizuku
# UserService domain) at AFU, and classify each shot.
#
# WHY: the port (work/tools/ghostlock-app) lands doors ~20% at AFU.  Upstream has only ever been run
# here in the *app* domain (BFU), where it panicked at W1 -- that is a different question.  Upstream
# claims ~95% on devices it has hard-gated; dace was NEVER gated.  So this answers the user's question
# directly: is the ~20% our port's fault, or is it the primitive/this device?
#
# Upstream's own markers (from src/core/session/*): "w2 never rooted a child" vs a rooted child,
# "temporary root ready ...", "KernelSU ready", "enforce=0 (still permissive)".
# NOTE: upstream's frontend is RootChild -> ksud late-load; ksud is NOT on this device, so the tail of
# its chain cannot complete.  What we compare is the EXPLOIT: does it reach W2 and root a child at all.
#
# Safety: /data + /cache only; no partition writes.  Device reboots between attempts.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
N="${1:-3}"
S="-s ${SERIAL:-C101X36101815}"
NAT="upstream/repo/build/native/ghostlock"
PROF="upstream/repo/build/kernel-profiles/5.15.144-android13-8-gc8ae98590581-ab151.bin"
OUT="upstr-$(date '+%m%d_%H%M%S')"; mkdir -p "$OUT"
sh_(){ timeout 30 adb $S shell "$1" 2>&1 | tr -d '\r'; }
bid(){ sh_ 'cat /proc/sys/kernel/random/boot_id 2>/dev/null'; }
waitboot(){ for i in $(seq 1 50); do sleep 6; [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && return 0; done; return 1; }

echo "N=$N OUT=$OUT" | tee "$OUT/run.txt"
adb $S push "$NAT"  /data/local/tmp/glup  2>&1 | tail -1 | tee -a "$OUT/run.txt"
adb $S push "$PROF" /data/local/tmp/dace.bin 2>&1 | tail -1 | tee -a "$OUT/run.txt"
sh_ 'chmod 755 /data/local/tmp/glup; ls -la /data/local/tmp/glup /data/local/tmp/dace.bin' | tee -a "$OUT/run.txt"

for i in $(seq 1 "$N"); do
  echo "=== upstream shot $i/$N ===" | tee -a "$OUT/run.txt"
  PIN=8848 bash unlock-afu.sh 2>&1 | tail -2 | tee -a "$OUT/run.txt"
  b0="$(bid)"; echo "  boot0=$b0" | tee -a "$OUT/run.txt"
  sh_ 'rm -f /data/local/tmp/glup.out' >/dev/null 2>&1
  # LIVE logcat: a panic reboots the device before any post-hoc copy can run, so the
  # only way to see WHERE upstream died is to stream logcat to the host during the run.
  ( timeout 300 adb $S logcat -v threadtime > "$OUT/logcat-$i.txt" 2>&1 ) & LP=$!
  sleep 1
  sh_ 'cd /data/local/tmp && setsid ./glup --load-prebuilt-profile /data/local/tmp/dace.bin >/data/local/tmp/glup.out 2>&1 & echo launched' | tee -a "$OUT/run.txt"
  # observe
  panicked=0
  for t in $(seq 1 16); do
    sleep 15
    b="$(bid)"
    if [ -z "$b" ] || [ "$b" != "$b0" ]; then echo "  PANIC/REBOOT t=$((t*15))s" | tee -a "$OUT/run.txt"; panicked=1; break; fi
    al="$(sh_ 'ps -A -o NAME 2>/dev/null | grep -c "^glup$"')"
    [ "$al" = "0" ] && { echo "  exited t=$((t*15))s" | tee -a "$OUT/run.txt"; break; }
    echo "  alive t=$((t*15))s" | tee -a "$OUT/run.txt"
  done
  timeout 5 adb $S shell 'cat /data/local/tmp/glup.out 2>/dev/null' > "$OUT/shot-$i.out" 2>/dev/null
  kill $LP 2>/dev/null
  echo "  --- upstream output (last 60) ---" | tee -a "$OUT/run.txt"
  grep -aE "w2 |w1 |W1|W2|W3|rooted|permissive|enforce|KernelSU|route|stage|panic|error" "$OUT/shot-$i.out" | tail -25 | tee -a "$OUT/run.txt"
  if [ "$panicked" = 1 ]; then
    echo "  --- CRASH SITE (from live logcat) ---" | tee -a "$OUT/run.txt"
    grep -aoE "Comm: [A-Za-z0-9_.-]+|rt_mutex_adjust_prio_chain\+0x[0-9a-f]+|rb_erase\+0x[0-9a-f]+|queued_spin_lock_slowpath\+0x[0-9a-f]+|refcount_[a-z_]+\+0x[0-9a-f]+" "$OUT/logcat-$i.txt" 2>/dev/null | sort | uniq -c | sort -rn | head -6 | tee -a "$OUT/run.txt"
    echo "  --- last upstream stdout lines before death ---" | tee -a "$OUT/run.txt"
    grep -a "glup\|ghostlock\|\[route\]\|\[spray\]\|W1\|W2" "$OUT/logcat-$i.txt" 2>/dev/null | tail -12 | tee -a "$OUT/run.txt"
  fi
  echo "  --- root procs ---" | tee -a "$OUT/run.txt"
  sh_ 'ps -A -o PID,USER,LABEL,NAME 2>/dev/null | grep -E "^ *[0-9]+ root" | tail -6' | tee -a "$OUT/run.txt"
  adb $S reboot >/dev/null 2>&1; waitboot
done
echo "OUT=$OUT"
