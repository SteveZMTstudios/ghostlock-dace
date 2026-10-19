#!/usr/bin/env bash
# =============================================================================
# app-bootstrap.sh -- exercise the REAL bootstrap: arm the app, then hand the
# trigger to BootReceiver (the same receiver that fires on BOOT_COMPLETED), and
# watch what the app's own interfaces do.
#
# WHY NOT RunActivity: RunActivity is the DEBUG entry.  It launches
# ExploitService without a mode, so the service takes MODE_W1 and -- measured
# 2026-10-12 12:58 -- `if (jailbreak)` is false, which means
# ExploitService.prepareEnv() never runs: no GHOSTLOCK_HOME, no STATUS_FILE, no
# PAYLOAD_LOG, nothing to forward to the runner.  The payload then falls back to
# its own default home and every app-side interface is inert
# (logcat: "recipe keys=31 (app env forwarded=0)", payload: "runtime home=/data/local/tmp").
#
# BootReceiver passes MODE_JAILBREAK, so prepareEnv() runs and the app's own
# paths are what the payload uses.  This script drives exactly that path without
# a reboot: force-stop -> write the arm into the app's device-protected prefs ->
# broadcast BOOT_COMPLETED at the receiver.
#
# Env knob: RUNNER_ENV='K=V;K=V'  (empty = no override; the app's own derived
# config is then the whole configuration).
# =============================================================================
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG="${PKG:-io.github.ghostlock.dace}"
NATIVE=/data/local/tmp/.ghostlock_native.log
WAIT="${WAIT:-300}"
REV="${RUNNER_ENV:-GHOSTLOCK_FLUSH=0}"
PIN="${UNLOCK_PIN:-8848}"
OUT="bootstrap-$(date '+%m%d_%H%M%S')"
mkdir -p "$OUT"

sh_() { timeout 60 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }

echo "===== preconditions ====="
su_user="$(sh_ "ps -A -o NAME,USER 2>/dev/null | awk '\$1==\"shizuku_server\"{print \$2}' | head -1")"
if [ "$su_user" != "shell" ]; then bash shizuku-start.sh >/dev/null 2>&1; sleep 3; fi
su_user="$(sh_ "ps -A -o NAME,USER 2>/dev/null | awk '\$1==\"shizuku_server\"{print \$2}' | head -1")"
echo "[shizuku] server user=${su_user:-none} (want shell)"
[ "$su_user" = "shell" ] || { echo "[fatal] no uid-2000 shizuku_server"; exit 5; }

st="$(sh_ "echo -n 'unlock_time='; dumpsys user 2>/dev/null | grep -m1 'Unlock time' | sed 's/^ *//'; \
           echo -n 'state='; dumpsys user 2>/dev/null | sed -n 's/.*State: \(RUNNING_[A-Z]*\).*/\1/p' | head -1; \
           echo -n 'boot_id='; cat /proc/sys/kernel/random/boot_id; \
           echo -n 'battery='; dumpsys battery 2>/dev/null | sed -n 's/.*level: //p' | head -1")"
printf '%s\n' "$st" > "$OUT/regime.txt"
echo "[regime] $(printf '%s' "$st" | tr '\n' ' ')"
printf '%s\n' "$st" | grep -q 'unlock_time=.*[0-9]' || { echo "[fatal] not AFU"; exit 7; }
bi0="$(printf '%s' "$st" | grep -o 'boot_id=.*' | cut -d= -f2)"

echo "===== arm the app (device-protected prefs) ====="
sh_ "am force-stop $PKG" >/dev/null
sh_ "run-as $PKG mkdir -p shared_prefs" >/dev/null
sh_ "run-as $PKG sh -c 'cat > shared_prefs/ghostlock.jailbreak.xml <<EOF
<?xml version=\"1.0\" encoding=\"utf-8\" standalone=\"yes\" ?>
<map>
    <boolean name=\"armed\" value=\"true\" />
    <string name=\"runner_env\">$REV</string>
</map>
EOF'" >/dev/null
echo "[arm] armed=true runner_env='$REV'"
sh_ "run-as $PKG cat shared_prefs/ghostlock.jailbreak.xml" | sed 's/^/  /'

sh_ "rm -f $NATIVE" >/dev/null
( timeout $((WAIT + 60)) adb $SERIAL logcat -v time -s GhostLock:V GhostLockSvc:V Shizuku:V Service:V \
    > "$OUT/logcat.txt" 2>&1 & )
sleep 1

echo "===== fire BootReceiver (BOOT_COMPLETED) ====="
sh_ "am broadcast -a android.intent.action.BOOT_COMPLETED -n $PKG/.BootReceiver" | head -3
t=0; res="timeout"
while [ "$t" -lt "$WAIT" ]; do
  sleep 15; t=$((t + 15))
  snap="$(sh_ "echo bi=\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null); \
               echo doors=\$(grep -c 'doors open' $NATIVE 2>/dev/null); \
               echo fin=\$(grep -cE 'exploit complete|failed after|Write 1 failed' $NATIVE 2>/dev/null)")"
  gv() { printf '%s\n' "$snap" | grep -m1 "^$1=" | cut -d= -f2- | tr -d ' \r'; }
  bi="$(gv bi)"; doors="$(gv doors)"; fin="$(gv fin)"
  echo "  [t=${t}s] bi=${bi:0:8} doors=$doors fin=$fin"
  [ -z "$bi" ] && { res="PANIC(offline)"; break; }
  [ "$bi" != "$bi0" ] && { res="PANIC(reboot)"; break; }
  case "$doors" in ''|*[!0-9]*) ;; 0) ;; *) res="DOORS-OPEN"; break ;; esac
  case "$fin"   in ''|*[!0-9]*) ;; 0) ;; *) res="finished(no doors)"; break ;; esac
done
echo "[verdict] $res (t=${t}s)"
sh_ "cat $NATIVE" > "$OUT/native.log" 2>/dev/null
timeout 30 adb $SERIAL shell "cat /sys/fs/pstore/dmesg-ramoops-0" > "$OUT/ramoops.txt" 2>/dev/null

echo "===== app interfaces on THIS run ====="
echo "-- status file --";    sh_ "run-as $PKG cat files/jailbreak/status" | sed 's/^/  /'
echo "-- payload.log (tail) --"; sh_ "run-as $PKG tail -4 files/jailbreak/payload.log" | sed 's/^/  /'
echo "-- app files --";      sh_ "run-as $PKG ls -l files/ | head -12" | sed 's/^/  /'
FILES="/data/user_de/0/$PKG/files"
echo "-- runAsRoot: su -c id --"
sh_ "$FILES/su -c 'id' 2>&1" | sed 's/^/  /'
echo "[out] $OUT"
