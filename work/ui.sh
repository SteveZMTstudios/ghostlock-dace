#!/usr/bin/env bash
# ui.sh -- operate the WATCH's own UI from this side WITHOUT eyes.
#
# WHY: the simulation wants the trigger to come from the DEVICE, not from a host
# script driving the payload.  The watch has no display the operator can see
# here, so a "tap" has to be FOUND, not guessed: uiautomator reports the real
# view tree, with bounds, for whatever is on screen right now.
#
#   ui.sh dump                  print every node that has text / desc / is clickable
#   ui.sh top                   the focused window
#   ui.sh wake                  wake the screen and dismiss AOD
#   ui.sh tap <text>            tap the centre of the first node whose text contains it
#   ui.sh tapdesc <desc>        same, against content-desc
#   ui.sh find <text> [n]       scroll up/down (watching the dump) until the text
#                               appears, then tap it.  This is what makes the flow
#                               possible without eyes: the chip sits somewhere in a
#                               LazyColumn and its position is not knowable a priori.
#   ui.sh open <label> [n]      open an app from the WEAR LAUNCHER: HOME, swipe up
#                               for the app list, scroll until <label> appears, tap.
set -u
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1
SER="-s ${ANDROID_SERIAL:-C101X36101815}"
DEV=/data/local/tmp/ui.xml
LOCAL=.ui.xml

sh_() { timeout 30 adb $SER shell "$1" 2>&1 | tr -d '\r'; }

dump() {
  sh_ "uiautomator dump $DEV >/dev/null 2>&1" >/dev/null 2>&1
  timeout 40 adb $SER shell "cat $DEV" 2>/dev/null | tr -d '\r' > "$LOCAL"
}

nodes() {
  python - "$LOCAL" <<'PY'
import re,sys
try: s=open(sys.argv[1],encoding='utf-8',errors='replace').read()
except Exception: sys.exit(0)
for m in re.finditer(r'<node\b[^>]*>', s):
    t=m.group(0)
    def g(k):
        mm=re.search(k+r'="([^"]*)"',t); return mm.group(1) if mm else ''
    txt,desc,cl,b=g('text'),g('content-desc'),g('clickable'),g('bounds')
    if txt or desc or cl=='true':
        print(f"{txt}\t{desc}\t{cl}\t{b}")
PY
}

centre() {
  python - "$LOCAL" "$1" "$2" <<'PY'
import re,sys
try: s=open(sys.argv[1],encoding='utf-8',errors='replace').read()
except Exception: sys.exit(0)
want,key=sys.argv[2],sys.argv[3]
for m in re.finditer(r'<node\b[^>]*>', s):
    t=m.group(0)
    mm=re.search(key+r'="([^"]*)"',t)
    if mm and want in mm.group(1):
        b=re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', t)
        if b:
            x1,y1,x2,y2=map(int,b.groups()); print(f"{(x1+x2)//2} {(y1+y2)//2}"); break
PY
}

case "${1:-dump}" in
  dump) dump; nodes ;;
  top)  sh_ 'dumpsys window 2>/dev/null | grep -m2 -E "mCurrentFocus|mFocusedApp"' ;;
  wake)
    sh_ 'input keyevent 224' >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 82'  >/dev/null 2>&1; sleep 1
    sh_ 'wm dismiss-keyguard' >/dev/null 2>&1; sleep 1
    ;;
  tap|tapdesc)
    key=text; [ "$1" = "tapdesc" ] && key=desc
    dump
    c="$(centre "${2:?usage: ui.sh tap <text>}" "$key")"
    [ -n "$c" ] || { echo "[ui] not on screen: $key~'$2'"; nodes; exit 3; }
    echo "[ui] tap $key~'$2' at $c"
    sh_ "input tap $c" >/dev/null 2>&1
    ;;
  find)
    want="${2:?usage: ui.sh find <text> [scrolls]}"
    found=0
    for d in up down up down up down; do
      dump
      c="$(centre "$want" text)"
      if [ -n "$c" ]; then echo "[ui] found '$want' at $c (dir=$d)"; sh_ "input tap $c" >/dev/null 2>&1; found=1; break; fi
      if [ "$d" = "up" ]; then sh_ 'input swipe 233 380 233 130 200' >/dev/null 2>&1; else sh_ 'input swipe 233 130 233 380 200' >/dev/null 2>&1; fi
      sleep 1
    done
    [ "$found" = "1" ] || { echo "[ui] '$want' not found after scrolling"; exit 3; }
    ;;
  open)
    label="${2:?usage: ui.sh open <label> [pages]}"; max="${3:-8}"
    sh_ 'input keyevent 224' >/dev/null 2>&1; sleep 1
    sh_ 'input keyevent 82'  >/dev/null 2>&1; sleep 1
    # On THIS watch (Wear 4 / Mobvoi) the app list is the STEM_PRIMARY button,
    # not "swipe up from the watch face" -- a swipe up opens the NOTIFICATION
    # stream instead (measured 2026-10-12 17:12: the dump was a Telegram list).
    sh_ 'input keyevent 264' >/dev/null 2>&1; sleep 2
    ok=0
    for i in $(seq 1 "$max"); do
      dump
      c="$(centre "$label" text)"; [ -n "$c" ] || c="$(centre "$label" content-desc)"
      if [ -n "$c" ]; then echo "[ui] launcher: '$label' at $c (page $i)"; sh_ "input tap $c" >/dev/null 2>&1; ok=1; break; fi
      sh_ 'input swipe 233 380 233 130 200' >/dev/null 2>&1; sleep 1
    done
    [ "$ok" = "1" ] || { echo "[ui] launcher: '$label' not found in $max pages"; dump; nodes; exit 3; }
    ;;
  *) echo "usage: ui.sh dump|top|wake|tap <text>|tapdesc <desc>|find <text>|open <label>"; exit 2 ;;
esac
