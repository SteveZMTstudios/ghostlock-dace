#!/usr/bin/env bash
# Fire by TAPPING the app's own button -- the real-user path, not `am start RunActivity`.
# Verifies the app is in the foreground before EVERY tap, and re-reads the UI tree
# each attempt (uiautomator) so the coordinate is the button's, not a guess.
export MSYS_NO_PATHCONV=1
SER="-s C101X36101815"; PKG=io.github.ghostlock.dace
W="E:/Users/Documents/Agent Workspace/security-audit/work"
LOG=/data/local/tmp/.ghostlock_native.log
say(){ echo "[$(date +%H:%M:%S)] $*"; }

say "== unlock + shizuku =="
adb $SER shell 'input keyevent 224' >/dev/null 2>&1; sleep 1
adb $SER shell 'input swipe 233 400 233 120 300' >/dev/null 2>&1; sleep 2
bash "$W/shizuku-start.sh" >/dev/null 2>&1
adb $SER shell "rm -f $LOG" >/dev/null 2>&1

for i in 1 2 3 4 5; do
  adb $SER shell "am start -n $PKG/.MainActivity" >/dev/null 2>&1; sleep 3
  fg=$(adb $SER shell "dumpsys window 2>/dev/null | grep -m1 mFocusedApp" | tr -d '\r')
  case "$fg" in *MainActivity*) ;; *) say "attempt $i: not in the foreground -> $fg"; continue;; esac

  adb $SER shell "rm -f /sdcard/ui.xml; uiautomator dump /sdcard/ui.xml" >/dev/null 2>&1
  adb $SER pull /sdcard/ui.xml "$W/.ui.xml" >/dev/null 2>&1
  out=$(python - "$W/.ui.xml" <<'PY'
import re,sys
try: t=open(sys.argv[1],encoding='utf-8',errors='ignore').read()
except Exception: t=''
for m in re.finditer(r'<node[^>]*text="([^"]*)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"',t):
    txt=m.group(1)
    if any(k in txt for k in ("越狱","一键","Magisk","打开")):
        x1,y1,x2,y2=(int(m.group(i)) for i in (2,3,4,5))
        print((x1+x2)//2,(y1+y2)//2,txt.replace(" ","_")); break
else:
    # no text match: fall back to the widest clickable node
    best=None
    for m in re.finditer(r'<node[^>]*clickable="true"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"',t):
        x1,y1,x2,y2=(int(m.group(i)) for i in (1,2,3,4))
        w=(x2-x1)*(y2-y1)
        if best is None or w>best[0]: best=(w,(x1+x2)//2,(y1+y2)//2)
    print(best[1],best[2],"clickable") if best else print("-","-","none")
PY
)
  X=$(echo "$out" | awk '{print $1}'); Y=$(echo "$out" | awk '{print $2}'); TXT=$(echo "$out" | awk '{print $3}')
  say "attempt $i: button=[$TXT] at ($X,$Y)"
  [ "$X" = "-" ] && { say "  no button found in the UI tree"; continue; }

  adb $SER shell "input tap $X $Y" >/dev/null 2>&1; sleep 6
  if [ "$(adb $SER shell "ps -A -o NAME= | grep -c libghostlock" 2>/dev/null | tr -d '\r ')" != "0" ]; then
    say "run started by the tap"; exit 0
  fi
  say "  the tap did not start a run"
done
say "FAILED: no run started by tapping"
exit 1
