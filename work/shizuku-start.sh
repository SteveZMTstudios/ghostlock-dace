#!/usr/bin/env bash
# =============================================================================
# shizuku-start.sh <TOKEN>  -- start the Shizuku server over adb.
#
# WHY THIS FILE EXISTS, and why it needs a TOKEN you have to fetch by hand.
#
# The app's shell-domain route (AFU + Shizuku) is the only route with a certified
# success on this device, and it is the route that needs NO W3 (the shell domain
# runs with Seccomp: 0, so the payload prints "skipping W3").  Its one missing
# piece is that the Shizuku SERVER must be running, and the server cannot be
# started by us on this device.  Measured 2026-10-08 19:50-20:00:
#
#   * the manager app was running, the permission was granted, and NO server
#     process existed (the driver's own log: "Shizuku: 未运行");
#   * Shizuku's official route writes start.sh into
#     /storage/emulated/0/Android/data/moe.shizuku.privileged.api/ -- and that
#     path DOES NOT EXIST on this unit (/storage/emulated/0 is empty), so the
#     official "start via ADB" flow cannot be used as shipped;
#   * the class name is NOT the moe package.  The server main class is
#     rikka.shizuku.server.ShizukuService (found by enumerating the dex:
#     moe.shizuku.server.* does not exist; moe.shizuku.starter.ServiceStarter is
#     only the launcher, invoked exactly like assets/rish invokes its loader:
#         app_process -Djava.class.path=<apk> /system/bin --nice-name=<n> <main> <args>
#     );
#   * and the starter takes --token=, --package=, --class= (NOT --apk=);
#   * moe.shizuku.manager.starter.StarterActivity, the screen that both GENERATES
#     the token and displays the command, is NOT exported, so `adb shell am start`
#     cannot open it and no third party can mint a token.
#
# Consequence: passing a token we invented is rejected by the manager --
#     E ShizukuManager: java.lang.IllegalArgumentException: unable to find token probe1
# -- because the manager only accepts tokens IT issued.  So the token has to come
# from the Shizuku UI: open Shizuku on the watch, tap the ADB start entry, and
# read the token out of the command it shows.  Then run this script with it.
#
# For a flow with NO PC at all, Shizuku 13 has its own answer, and it is the only
# genuine self-bootstrap path: Wi-Fi + Developer options -> Wireless debugging,
# paired once with Shizuku (the manager ships moe.shizuku.manager.adb.
# AdbPairingClient / AdbPairingService and a BootCompleteReceiver for exactly
# this).  After that pairing Shizuku starts its own server with a token it issues
# itself, so this script is not needed.  Measured here: adb_wifi_enabled=0 and
# wifi_on=0, i.e. that setup has never been done on this unit.
#
# Safety: starts a uid-2000 process.  It writes nothing outside /data/local/tmp.
# =============================================================================
set -u
export MSYS_NO_PATHCONV=1
TOKEN="${1:?usage: shizuku-start.sh <token>   (read it from Shizuku's ADB start page)}"
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG_NAME=moe.shizuku.privileged.api

sh_() { timeout 30 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }

APK="$(sh_ "pm path $PKG_NAME" | sed -n 's/^package://p' | head -1)"
if [ -z "$APK" ]; then
  echo "[fatal] $PKG_NAME is not installed"; exit 2
fi
echo "[info] manager apk = $APK"

# Already up?  (uid 2000 process named shizuku_server)
if [ "$(sh_ "ps -A -o NAME,USER | awk '\$1==\"shizuku_server\"{print \$2}' | head -1")" = "shell" ]; then
  echo "[ok] a shizuku_server is already running as uid 2000"
  exit 0
fi

# The exact command, and it is the only shape that works here:
#   CLASSPATH=<manager apk>
#   app_process /system/bin --nice-name=shizuku_server
#   moe.shizuku.starter.ServiceStarter --token=<t> --package=<pkg> --class=rikka.shizuku.server.ShizukuService
CMD="nohup env CLASSPATH='$APK' /system/bin/app_process /system/bin --nice-name=shizuku_server \
moe.shizuku.starter.ServiceStarter --token='$TOKEN' --package='$PKG_NAME' \
--class=rikka.shizuku.server.ShizukuService >/data/local/tmp/shizuku.start.log 2>&1 </dev/null &"
echo "[info] starting the server (log: /data/local/tmp/shizuku.start.log)"
adb $SERIAL logcat -c >/dev/null 2>&1
sh_ "$CMD" >/dev/null

for i in $(seq 1 12); do
  sleep 2
  user="$(sh_ "ps -A -o NAME,USER | awk '\$1==\"shizuku_server\"{print \$2}' | head -1")"
  if [ "$user" = "shell" ]; then
    echo "[ok] shizuku_server is running as uid 2000 -- the app's Shizuku route can now bind"
    echo "[next] in the app: route=shizuku (it is the default) -- Shizuku should read '就绪 (shell)'"
    exit 0
  fi
done

echo "[fail] no uid-2000 shizuku_server after ~24 s.  Last relevant log lines:"
adb $SERIAL logcat -d 2>/dev/null | grep -iE "ShizukuServiceStarter|shizuku_server|unable to find token|Exception" | tail -8 | sed 's/^/    /'
echo "[hint] \"unable to find token\" means the manager did not issue this token: reopen"
echo "       Shizuku's ADB start page and copy the token from the command it shows."
exit 3
