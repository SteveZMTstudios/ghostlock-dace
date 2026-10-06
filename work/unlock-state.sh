#!/bin/bash
# unlock-state.sh -- BFU / AFU gate.
#
# WHY THIS EXISTS: every panic from the exploit reboots the watch, and a rebooted
# Android sits at the LOCK SCREEN -- i.e. BFU (Before First Unlock).  In BFU the
# CE (credential-encrypted) part of /data is not available, so anything that
# touches an app's own data, or that makes the package manager read an APK's
# signing block, can behave completely differently than in AFU.  Until
# 2026-10-05 20:50 this was NOT recorded with any measurement, which makes those
# measurements un-attributable -- exactly the same failure mode as the stale
# recipe.env and the PROVEN binary trap: a variable nobody wrote down.
#
# On this watch it has already caused two misreads:
#   * `ls /data/app/*/<pkg>*` -> "No such file or directory" was read as
#     "the Magisk app was uninstalled".  It is NOT evidence of anything: /data/app
#     is drwx--x--x system:system, so the shell cannot list it and the glob simply
#     does not expand.  `pm path` is the only valid test.
#   * magiskd answered a su request with
#     "pkg: APK signature mismatch" + "su: request rejected (2000)" -- which is
#     what a daemon that cannot read the APK would say.  Whether BFU caused that
#     has NOT been decided; it needs one re-test under AFU.
#
# Usage: work/unlock-state.sh          (prints one line, exit 0 = AFU, 3 = BFU)
export MSYS_NO_PATHCONV=1
SER="${ANDROID_SERIAL:-}"
[ -n "$SER" ] || SER="$(adb devices -l 2>/dev/null | awk '/ device /{print $1}' | head -1)"
[ -n "$SER" ] || { echo "UNKNOWN (no adb device)"; exit 5; }
export ANDROID_SERIAL="$SER"

s=$(timeout 60 adb shell '
  printf "ce_available=%s\n" "$(getprop sys.user.0.ce_available)"
  printf "vold_decrypt=%s\n" "$(getprop vold.decrypt)"
  printf "user_state=%s\n" "$(dumpsys user 2>/dev/null | sed -n "s/.*State: \(RUNNING_[A-Z]*\).*/\1/p" | head -1)"
' 2>&1 | tr -d "\r")

ce=$(printf '%s\n' "$s" | sed -n 's/^ce_available=//p')
st=$(printf '%s\n' "$s" | sed -n 's/^user_state=//p')
vd=$(printf '%s\n' "$s" | sed -n 's/^vold_decrypt=//p')

if [ "$ce" = "true" ] || [ "$st" = "RUNNING_UNLOCKED" ]; then
  echo "AFU (unlocked)  ce_available=$ce user_state=$st vold.decrypt=[$vd]"
  exit 0
fi
echo "BFU (locked)    ce_available=$ce user_state=$st vold.decrypt=[$vd]"
echo "  -> CE storage unavailable; measurements taken now are NOT comparable with AFU ones."
echo "  -> ask the operator to unlock the watch (enter the screen lock) before measuring."
exit 3
