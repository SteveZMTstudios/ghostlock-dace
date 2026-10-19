#!/usr/bin/env bash
# set-env.sh -- set/clear the app's `runner_env` override WITHOUT rebuilding the APK.
#
# WHY: Jailbreak.runnerEnv() merges recipe + derived + OVERRIDES (overrides last,
# so an override always wins), and the overrides come from the device-protected
# SharedPreferences key "runner_env" (Jailbreak.kt: KEY_RUNNER_ENV =
# Jailbreak.runnerEnvOverrides(), a ';'-separated K=V list).  That makes A/B of a
# GHOSTLOCK_* switch possible from adb in seconds, instead of a runner rebuild +
# gradle + reinstall cycle.
#
# The file lives in the DEVICE-PROTECTED store, so it is readable after a reboot
# even at BFU:
#   /data/user_de/0/<pkg>/shared_prefs/ghostlock.jailbreak.xml
#
# The FGS's own in-memory copy (ExploitService.payloadEnv) can overwrite these
# keys -- see ShizukuJailbreak: it puts runnerEnv first and payloadEnv last.  So
# only use this helper for keys the FGS does not itself set (e.g.
# GHOSTLOCK_LOCK_SRC, GHOSTLOCK_LOCK_MM, GHOSTLOCK_PAIRS, GHOSTLOCK_SYNTH_CRED).
#
#   set-env.sh 'GHOSTLOCK_LOCK_SRC=initmm;GHOSTLOCK_PAIRS=96'
#   set-env.sh --show
#   set-env.sh --clear
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
PKG=io.github.ghostlock.dace
DIR=/data/user_de/0/$PKG/shared_prefs
F=$DIR/ghostlock.jailbreak.xml
TMP=/data/local/tmp/_pref.xml

sh_() { timeout 30 adb $SER shell "$1" 2>&1 | tr -d '\r'; }

read_cur() { sh_ "run-as $PKG cat $F 2>/dev/null" | tr -d '\r'; }

write_file() {  # $1 = local path
  adb $SER push "$1" "$TMP" >/dev/null 2>&1
  sh_ "run-as $PKG sh -c 'mkdir -p $DIR; cat $TMP > $F'" >/dev/null 2>&1
  sh_ "rm -f $TMP" >/dev/null 2>&1
}

case "${1:---show}" in
  --show)
    echo "--- current $F ---"; read_cur
    ;;
  --clear)
    cur="$(read_cur)"
    if [ -z "$cur" ]; then echo "[ok] no prefs yet -- nothing to clear"; exit 0; fi
    printf '%s' "$cur" | grep -v 'runner_env' > ._pref.xml
    write_file ._pref.xml; rm -f ._pref.xml
    echo "[ok] runner_env removed"; echo "--- now ---"; read_cur
    ;;
  *)
    RAW="$1"
    cur="$(read_cur)"
    if [ -z "$cur" ]; then
      cat > ._pref.xml <<XML
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name="runner_env">$RAW</string>
</map>
XML
    else
      # drop any existing runner_env line, then insert before </map>
      printf '%s\n' "$cur" | grep -v 'runner_env' > ._pref.xml
      sed -i "s#</map>#    <string name=\"runner_env\">$RAW</string>\n</map>#" ._pref.xml
    fi
    write_file ._pref.xml; rm -f ._pref.xml
    echo "[ok] runner_env='$RAW'"; echo "--- now ---"; read_cur
    ;;
esac
