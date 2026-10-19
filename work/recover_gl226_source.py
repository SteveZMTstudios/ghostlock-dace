"""Recover the source that gl226 was actually built from.

build_gl.log records, for every build_gl.sh run, the exact NDK plus the sha256 of
each source file that went into the binary.  gl226's record is:

    NDK 27.0.12077973
    src/core/main.c       0b55f27a73b55728283ca81ca2a2f953f531963bcf079c711ad578fb6ad2af44
    src/core/fops.c       2cf9e36483528cb079f42839f06b34aa7679aad212350c52c46ee13dd6af447a
    src/core/util.c       55526c2ba0af3d0f61158f64427f5863006a4f6bd5c3edcf35e1c0c8de0c8663
    src/core/target.h     d334af1f1969278fdf3e9f747e0b0ce3525c4f23e22e49b85782426bc41dcb67
    src/core/common.h     26bf5c952944467c5b11f2a20ed0263782881ca7b8ceb13c2e28d52cdfe8f57f
    -> d583e92647962c60776abc7b0915685bdd95e8f01c5f2a3b4968a2a486ea7cb3

No commit matches those hashes, so the tree that produced the only artefact with
landing records was never committed.  This script looks for each blob ANYWHERE in
the object database (including unreferenced ones), which is where a `git stash`,
an amended commit or a dropped branch would leave it.

Run from the ghostlock-app repository root.
"""

import hashlib
import subprocess
import sys

WANT = {
    "src/core/main.c": "0b55f27a73b55728283ca81ca2a2f953f531963bcf079c711ad578fb6ad2af44",
    "src/core/fops.c": "2cf9e36483528cb079f42839f06b34aa7679aad212350c52c46ee13dd6af447a",
    "src/core/util.c": "55526c2ba0af3d0f61158f64427f5863006a4f6bd5c3edcf35e1c0c8de0c8663",
    "src/core/target.h": "d334af1f1969278fdf3e9f747e0b0ce3525c4f23e22e49b85782426bc41dcb67",
    "src/core/common.h": "26bf5c952944467c5b11f2a20ed0263782881ca7b8ceb13c2e28d52cdfe8f57f",
}
by_want = {v: k for k, v in WANT.items()}


def main() -> int:
    # Every blob in the object database, referenced or not.
    listing = subprocess.run(
        ["git", "cat-file", "--batch-all-objects", "--batch-check=%(objectname) %(objecttype)"],
        capture_output=True, text=True, check=True).stdout

    blobs = [line.split()[0] for line in listing.splitlines()
             if line.split() and line.split()[1] == "blob"]
    print(f"scanning {len(blobs)} blobs in the object database", flush=True)

    found: dict[str, str] = {}
    # One batched cat-file for the whole database; parse the framing by hand.
    proc = subprocess.Popen(["git", "cat-file", "--batch"], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE)
    proc.stdin.write(("\n".join(blobs) + "\n").encode())
    proc.stdin.close()
    for sha in blobs:
        header = proc.stdout.readline().split()
        if len(header) != 3:
            continue
        n = int(header[2])
        body = proc.stdout.read(n)
        proc.stdout.read(1)  # trailing newline
        got = hashlib.sha256(body).hexdigest()
        if got in by_want:
            found[by_want[got]] = sha
            print(f"  MATCH {by_want[got]} -> blob {sha}", flush=True)
    proc.wait()

    missing = [k for k in WANT if k not in found]
    for path in sorted(WANT):
        print(f"{'FOUND  ' if path in found else 'MISSING'} {path}")
    if missing:
        print(f"\n{len(missing)} file(s) are not in the object database at all -> "
              f"that source only ever existed in the working tree.", file=sys.stderr)
        return 1

    with open("gl226-sources.txt", "w", encoding="ascii") as fh:
        for path, sha in sorted(found.items()):
            fh.write(f"{path}\t{sha}\t{WANT[path]}\n")
    print("\nwrote gl226-sources.txt")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())