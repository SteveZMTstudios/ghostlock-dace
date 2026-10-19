#!/usr/bin/env bash
# =============================================================================
# shizuku-start.sh  -- start the Shizuku server over adb.   NO TOKEN NEEDED.
#
# THE ACTUAL MECHANISM (corrected 2026-10-08 20:38; the previous version of this
# file was wrong and cost a day).
#
# The Shizuku manager APK ships a STARTER BINARY next to its apk:
#
#     /data/app/~~<hash>/moe.shizuku.privileged.api-<hash>/lib/arm/libshizuku.so
#
# It is not a library you link -- it is an executable.  Run it once as uid 2000
# (adb shell is uid 2000) and it does everything itself:
#
#     $ adb shell /data/app/.../lib/arm/libshizuku.so
#     info: starter begin
#     info: killing old process...
#     info: apk path is /data/app/.../base.apk
#     info: starting server...
#     info: shizuku_server pid is 2893
#     info: shizuku_starter exit with 0
#
# and `shizuku_server` then runs with Uid 2000, PPid 1 (reparented).  That is the
# whole flow: no token, no broadcast, no exported activity, no /storage/emulated/0
# directory, no `app_process` incantation of our own.
#
# WHAT WAS WRONG BEFORE.  The old version tried to start the server CLASS by hand:
#     app_process ... moe.shizuku.starter.ServiceStarter --token=... --class=rikka.shizuku.server.ShizukuService
# and concluded "only the manager can start it" because a hand-made token was
# rejected ("unable to find token probe1").  That conclusion was false: the token
# dance is the STARTER's internal business, and the supported way to trigger it is
# simply to execute libshizuku.so.  Do not hand-roll it.
#
# The same command is what the Shizuku app's "通过 ADB 启动" page shows, so the
# manager UI and this script now describe one and the same mechanism.
#
# Safety: starts a uid-2000 process.  It writes nothing outside /data/local/tmp.
# =============================================================================
set -u
export MSYS_NO_PATHCONV=1
SERIAL="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG_NAME=moe.shizuku.privileged.api

sh_() { timeout 30 adb $SERIAL shell "$1" 2>&1 | tr -d '\r'; }

# ---- already up? (uid 2000 process named shizuku_server) ---------------------
if [ "$(sh_ "ps -A -o NAME,USER | awk '\$1==\"shizuku_server\"{print \$2}' | head -1")" = "shell" ]; then
  echo "[ok] a shizuku_server is already running as uid 2000 -- nothing to do"
  exit 0
fi

APK="$(sh_ "pm path $PKG_NAME" | sed -n 's/^package://p' | head -1)"
if [ -z "$APK" ]; then
  echo "[fatal] $PKG_NAME is not installed"; exit 2
fi
echo "[info] manager apk = $APK"

# The starter sits beside base.apk, in the APK's own lib dir.
LIBDIR="$(dirname "$APK")/lib/arm"
STARTER="$LIBDIR/libshizuku.so"
if [ "$(sh_ "[ -x '$STARTER' ] && echo yes || echo no")" != "yes" ]; then
  echo "[fatal] starter not found or not executable: $STARTER"
  echo "        (ls of the dir follows)"; sh_ "ls -l '$LIBDIR'"
  exit 2
fi
echo "[info] starter = $STARTER"

# ---- run it.  It backgrounds its own server, so this returns quickly. --------
echo "[info] executing the starter (it starts + reparents shizuku_server itself)"
sh_ "cd /data/local/tmp && '$STARTER' >/data/local/tmp/shizuku.start.log 2>&1 &"

for i in $(seq 1 12); do
  sleep 2
  user="$(sh_ "ps -A -o NAME,USER | awk '\$1==\"shizuku_server\"{print \$2}' | head -1")"
  if [ "$user" = "shell" ]; then
    echo "[ok] shizuku_server is running as uid 2000 -- the app's Shizuku route can now bind"
    echo "[next] in the app: route=shizuku (it is the default); the chip should read '就绪 (shell)'"
    exit 0
  fi
done

echo "[fail] no uid-2000 shizuku_server after ~24 s.  Starter output:"
sh_ "cat /data/local/tmp/shizuku.start.log" | sed 's/^/    /'
echo "[note] if the starter printed its lines but no process appeared, check that the"
echo "       device is past BFU: the ShizukuProvider is not directBootAware, so the"
echo "       binder cannot be delivered until user 0 is RUNNING_UNLOCKED (AFU)."
exit 3
