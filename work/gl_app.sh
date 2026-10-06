#!/bin/bash
# Install and drive the GhostLock app on the watch.
#   usage: bash gl_app.sh [install|run|run-dry|log|uninstall|state]
set -o pipefail
export MSYS_NO_PATHCONV=1

APK="E:/Users/Documents/Agent Workspace/security-audit/work/GhostLockApp/app/build/outputs/apk/debug/app-debug.apk"
PKG="io.github.ghostlock.dace"

case "${1:-state}" in
install)
    adb install -r -d "$APK" 2>&1 | tail -5
    # Android 13+: a foreground service is invisible without this, and we use
    # one to keep lmkd from SIGKILLing the runner mid-spray.
    adb shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS 2>&1 | tail -2
    ;;
uninstall)
    adb uninstall "$PKG" 2>&1 | tail -2
    ;;
run)
    adb shell "am force-stop $PKG; am start -n $PKG/.MainActivity --ez autorun true --es mode ${2:-w1}" 2>&1 | tail -5
    ;;
run-dry)
    adb shell "am force-stop $PKG; am start -n $PKG/.MainActivity --ez autorun true --es mode dry" 2>&1 | tail -5
    ;;
start)
    adb shell "am start -n $PKG/.MainActivity" 2>&1 | tail -3
    ;;
log)
    # PoC lines + our own tags. Ctrl-C to stop.
    adb logcat -v time -s google_poc_app:V GhostLock:V magica:V
    ;;
state)
    echo -n "enforce: "; adb shell "cat /sys/fs/selinux/enforce"
    echo -n "getenforce: "; adb shell getenforce
    echo -n "uptime: "; adb shell "cat /proc/uptime"
    ;;
*)
    echo "usage: $0 [install|run|run-dry|log|uninstall|state|start]"
    ;;
esac
