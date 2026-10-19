#!/system/bin/sh
# glc.sh -- run ONE command through the payload's file channel.
#
# Why not just use the published `su`: the ghostlock `su` shim deliberately
# forwards to a REAL root manager first (/debug_ramdisk/su, /data/adb/magisk/su,
# ...).  Any half-staged Magisk therefore hijacks it, and the failure looks like
# "the channel is broken" when the channel is fine.  The file protocol has no
# such dependency: it is plain 0666 file I/O in the payload's home, reachable
# from this (shell) domain, and it is the SAME protocol the app uses
# (RootChannel.kt).
#
#   client: write "<nonce>\n<command>\n" into .glreq
#   payload: runs `sh -c <command>`, stdout+stderr -> .glout
#   payload: writes .glstate = "<nonce> <rc>"
HOME_DIR=${GHOSTLOCK_HOME:-/data/local/tmp/glh}
nonce="$(date +%s).$$.$RANDOM"
printf '%s\n%s\n' "$nonce" "$1" >"$HOME_DIR/.glreq" || { echo "glc: cannot write .glreq ($HOME_DIR)"; exit 125; }
i=0
while [ "$i" -lt 600 ]; do
  st="$(cat "$HOME_DIR/.glstate" 2>/dev/null)"
  case "$st" in
    "$nonce "*)
      rc="$(printf '%s' "$st" | cut -d' ' -f2)"
      cat "$HOME_DIR/.glout" 2>/dev/null
      exit "${rc:-0}" ;;
  esac
  sleep 0.1
  i=$((i + 1))
done
echo "glc: timeout waiting for .glstate in $HOME_DIR" >&2
exit 124
