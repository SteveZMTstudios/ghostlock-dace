#!/usr/bin/env python3
"""lint-handoff-cmd.py -- syntax-check the shell command that MagiskHandoff builds.

Why this exists
---------------
`MagiskHandoff` composes ONE shell command by appending ~30 fragments.  On
2026-10-27 a single misplaced `;` after `&` made the whole brace group
unparseable: sh refuses the entire command, so *nothing* runs -- not even the
first echo -- and the transcript silently keeps the previous run's content.
The shot looked like "handoff returned an error" and cost a device reboot.

Any fragment edit can reintroduce that class of bug and no Kotlin compiler can
see it.  So: pull the fragments out of the source in order, concatenate them,
substitute the runtime variables with dummies, and run `sh -n`.

Exit code 0 = the command parses.  Anything else = do NOT flash/fire.
"""
import re
import subprocess
import sys
import tempfile

SRC = ("work/GhostLockApp/app/src/main/java/io/github/ghostlock/dace/"
       "MagiskHandoff.kt")

# Runtime-only variables; values are irrelevant to `sh -n`.
DUMMY = {
    "$H": "/data/local/tmp",
    "$L": "/data/local/tmp/handoff.log",
    "$M": "/data/local/tmp/magisk",
    "$EN": "/data/local/tmp/magisk-enable.sh",
    "$ASM": "/data/local/tmp/from_app.sh",
    "$APK": "/data/app/x/base.apk",
}


def kotlin_unescape(s: str) -> str:
    out = []
    i = 0
    while i < len(s):
        c = s[i]
        if c == "\\" and i + 1 < len(s):
            n = s[i + 1]
            out.append({"n": "\n", "t": "\t", '"': '"', "\\": "\\", "$": "$"}.get(n, n))
            i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def fragments(src: str):
    """Every append("...") inside `val cmd = buildString { ... }`, in order."""
    # Anchor on the next statement instead of brace-matching: the fragments
    # themselves contain `{` and `}` (the brace group IS the command), so any
    # brace counter counts string contents and truncates the body early -- that
    # bug made this script "pass" while silently dropping the whole tail.
    start = src.index("val cmd = buildString {")
    end = src.index("val r = RootChannel.execIn(")
    body = src[start:end]
    # append( "..." ) -- single literal argument only
    for m in re.finditer(r'append\(\s*"((?:[^"\\]|\\.)*)"\s*\)', body, re.S):
        yield kotlin_unescape(m.group(1))


def main() -> int:
    src = open(SRC, encoding="utf-8").read()
    cmd = "".join(fragments(src))
    for k, v in DUMMY.items():
        cmd = cmd.replace(k, v)
    import os
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".handoff-cmd.sh")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(cmd)
    # Feed via stdin: a Windows path handed to bash -n is not resolvable.
    r = subprocess.run(["bash", "-n"], input=cmd, capture_output=True, text=True)
    print("fragments: %d chars" % len(cmd))
    if r.returncode == 0:
        print("sh -n: OK")
        return 0
    print("sh -n: FAILED\n" + r.stderr.strip())
    print("\n--- generated command ---\n" + cmd)
    return r.returncode


if __name__ == "__main__":
    sys.exit(main())
