#!/usr/bin/env bash
# magisk-shot.sh -- one bounded attempt at "root window -> session Magisk".
#
#   1. afu-shot.sh fresh (gl237 + the verified round157 switch set) gives a live
#      root channel at the window's $GHOSTLOCK_HOME (/data/local/tmp).
#   2. Over that channel, run magisk-bringup-dev.sh as root.  It applies the
#      sepolicy patch FIRST (that is the step 2026-10-12 13:44 skipped), then the
#      verified enable script.
#   3. Verify from the outside: magiskd's label, `magisk -v`, and a root shell.
#
# The window is not rebooted between 1 and 3, so a miss is cheap: no panic, no
# extra reboot -- the same property round154's witness gate gave the exploit.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
BIN="${BIN:-gl237}"
WAIT="${WAIT:-420}"
UNLOCK_PIN="${UNLOCK_PIN:-8848}"
KV="GHOSTLOCK_LOCK_MM=1;GHOSTLOCK_WITNESS_GATE=0;GHOSTLOCK_MAX_ATTEMPTS=1;GHOSTLOCK_SKIP_FINAL_EXEC=1;GHOSTLOCK_SKIP_W2B=1"

sh_() { timeout 40 adb $SER shell "$1" 2>&1 | tr -d '\r'; }

echo "===== boot wait ====="
for i in $(seq 1 48); do
  [ "$(timeout 5 adb $SER get-state 2>/dev/null | tr -d '\r')" = "device" ] && \
    [ "$(sh_ 'getprop sys.boot_completed')" = "1" ] && break
  sleep 5
done

echo "===== 1. exploit (fresh arm) ====="
st="$(EXTRA_KV="$KV" UNLOCK_PIN="$UNLOCK_PIN" BIN="$BIN" WAIT="$WAIT" bash afu-shot.sh fresh 2>&1)"
printf '%s\n' "$st" | grep -aE '^\[verdict\]|^\[out\]|^\[after |doors' | tail -6

OUT="$(printf '%s\n' "$st" | sed -n 's/.*>> \(afu-[0-9_]*\).*/\1/p' | head -1)"
[ -n "$OUT" ] || OUT="$(ls -dt afu-* 2>/dev/null | head -1)"
echo "run dir: $OUT"
doors="$(grep -ac 'doors open' "$OUT/gl.log" 2>/dev/null || echo 0)"
echo "doors=$doors"

if [ "$doors" = "0" ]; then
  echo "[stop] no window this attempt -- nothing to hand off.  (A miss is cheap:"
  echo "       no panic, device untouched.  Re-run for another sample.)"
  exit 2
fi

echo "===== 2. live channel check ====="
chk="$(sh_ 'GHOSTLOCK_HOME=/data/local/tmp /data/local/tmp/su -c "id; getenforce" 2>&1 | head -2')"
echo "$chk"
case "$chk" in *"uid=0"*) : ;; *) echo "[stop] channel did not answer uid=0"; exit 3 ;; esac

echo "===== 3. stage the bring-up ====="
adb $SER push magisk-bringup-dev.sh /data/local/tmp/magisk-bringup-dev.sh >/dev/null 2>&1
adb $SER push GhostLockApp/app/src/main/assets/ghostlock/magisk-enable.sh /data/local/tmp/mstg/magisk-enable.sh >/dev/null 2>&1
sh_ 'chmod 755 /data/local/tmp/magisk-bringup-dev.sh /data/local/tmp/mstg/magisk-enable.sh' >/dev/null
# the shim prefers a real root manager's su; a staged one would shadow OUR channel
sh_ 'rm -f /data/adb/magisk/su' >/dev/null
sh_ 'rm -f /data/local/tmp/magisk-bringup.log' >/dev/null

echo "===== 4. run bring-up as root over the channel ====="
sh_ 'GHOSTLOCK_HOME=/data/local/tmp /data/local/tmp/su -c "sh /data/local/tmp/magisk-bringup-dev.sh"' | tail -40

echo
echo "===== 5. the log ====="
sh_ 'cat /data/local/tmp/magisk-bringup.log 2>&1' | tail -60

echo
echo "===== 6. outside verdict ====="
echo "magiskd : $(sh_ 'ps -A -o PID,USER,NAME,LABEL 2>/dev/null | grep -i magiskd | tr "\n" "|"')"
echo "magisk -v: $(sh_ 'MAGISKTMP=/debug_ramdisk /debug_ramdisk/magisk -v 2>&1')"
echo "su (bare): $(sh_ 'su -c "id; getenforce" 2>&1 | head -3')"
echo "magisk.log tail:"; sh_ 'tail -6 /cache/magisk.log 2>&1'
echo "===== done ====="
